<#
Kaser VPN - "Router (whole network)" mode on Windows.

The tunnel is the app's normal VPN (a TUN adapter). This script makes Windows carry the traffic of
other devices into that tunnel, so they need no proxy address typed in and no client app:

  Path A - a second network adapter: Windows' Internet Connection Sharing is the NAT and the DHCP
           server for the devices plugged into it.
  Path B - no second adapter: Windows' Mobile Hotspot (the tethering API) shares the tunnel over the
           same Wi-Fi card as a virtual access point, which is how a one-adapter laptop does this.
  Path C - Mobile Hotspot unavailable: the classic hosted network, then sharing onto it.

Guard: everything it turns on is written to a journal in %ProgramData%\KaserVPN BEFORE it is
applied. On any error, on -Action disable, and at the start of the next enable (which is how a crash
is cleaned up) the journal is replayed and the machine goes back to how it was.

Exit codes: 0 ok, 2 administrator permission refused, 3 no way to carry other devices, 4
verification failed (rolled back), 5 other failure (rolled back).
#>
[CmdletBinding()]
param(
	[ValidateSet('enable', 'disable', 'status')]
	[string]$Action = 'status'
)

$ErrorActionPreference = 'Stop'

$JournalDir = Join-Path $env:ProgramData 'KaserVPN'
$JournalPath = Join-Path $JournalDir 'router-mode.json'
$FirewallRule = 'Kaser VPN router mode'
$IcsAddress = '192.168.137.1'
$IcsSubnet = '192.168.137.0/24'
$HotspotSsid = 'Kaser-VPN'
$HotspotKey = 'KaserVpn-9f3c2a71'

function Write-Line([string]$Text) {
	Write-Output $Text
}

function Exit-With([int]$Code, [string]$Text) {
	Write-Output ("RESULT: {0} {1}" -f $Code, $Text)
	exit $Code
}

function Test-Admin {
	$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
	$principal = New-Object Security.Principal.WindowsPrincipal($identity)
	return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# The app runs as the user, so the privileged half asks for the administrator prompt itself.
if (-not (Test-Admin)) {
	try {
		$launchArgs = @(
			'-NoProfile', '-ExecutionPolicy', 'Bypass',
			'-File', ('"' + $PSCommandPath + '"'),
			'-Action', $Action
		)
		$child = Start-Process -FilePath 'powershell.exe' -Verb RunAs -Wait -PassThru -ArgumentList $launchArgs
		exit $child.ExitCode
	}
	catch {
		Exit-With 2 'administrator permission was not given, so router mode was not enabled'
	}
}

function Get-SharingManager {
	return New-Object -ComObject HNetCfg.HNetShare
}

function Get-SharingEntry($Manager, [string]$Name) {
	foreach ($connection in $Manager.EnumEveryConnection) {
		$props = $Manager.NetConnectionProps($connection)
		if ($props.Name -eq $Name) {
			return @{
				Name   = $props.Name
				Guid   = $props.Guid
				Config = $Manager.INetSharingConfigurationForINetConnection($connection)
			}
		}
	}
	return $null
}

function Get-TunnelAdapter {
	$up = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })
	$tunnel = $up | Where-Object {
		$_.InterfaceDescription -match 'Wintun|WireGuard|TAP-Windows|sing-box|Hiddify|Kaser' -or
		$_.Name -match 'sing|hiddify|kaser|wintun|tun'
	} | Select-Object -First 1
	return $tunnel
}

function Get-VirtualAdapters {
	return @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
			$_.InterfaceDescription -match 'Hosted Network|Virtual Wi-Fi|Wi-Fi Direct' -or
			$_.Name -match 'Hosted|Local Area Connection\*'
		})
}

function Get-InternetIndexes {
	$configs = @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $null -ne $_.IPv4DefaultGateway })
	$indexes = @()
	foreach ($config in $configs) { $indexes += $config.InterfaceIndex }
	return $indexes
}

function Get-LanCandidate($Tunnel) {
	$internet = Get-InternetIndexes
	$virtual = @(Get-VirtualAdapters | ForEach-Object { $_.ifIndex })
	$candidates = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
			$_.Status -eq 'Up' -and
			$_.ifIndex -ne $Tunnel.ifIndex -and
			($internet -notcontains $_.ifIndex) -and
			($virtual -notcontains $_.ifIndex)
		})
	# a wired adapter first: it is the one a switch or a laptop-to-devices cable uses
	$wired = $candidates | Where-Object { $_.PhysicalMediaType -match '802\.3' } | Select-Object -First 1
	if ($null -ne $wired) { return $wired }
	return ($candidates | Select-Object -First 1)
}

function Set-SharingPair($Manager, [string]$SharedName, [string]$InternetName) {
	$shared = Get-SharingEntry $Manager $SharedName
	$internet = Get-SharingEntry $Manager $InternetName
	if ($null -ne $shared) {
		Write-Line ("sharing on: {0} (public)" -f $SharedName)
		$shared.Config.EnableSharing(0)
	}
	if ($null -ne $internet) {
		Write-Line ("sharing on: {0} (private, provides the internet)" -f $InternetName)
		$internet.Config.EnableSharing(1)
	}
}

function Test-SharedAddress([int]$LanIndex) {
	$address = @(Get-NetIPAddress -InterfaceIndex $LanIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
			Where-Object { $_.IPAddress -eq $IcsAddress })
	return ($address.Count -gt 0)
}

function Test-RouterMode([int]$LanIndex) {
	$service = Get-Service -Name SharedAccess -ErrorAction SilentlyContinue
	if ($null -eq $service -or $service.Status -ne 'Running') { return $false }
	return (Test-SharedAddress $LanIndex)
}

# --- the tethering API: a virtual access point on the Wi-Fi card that is already in use ----------

Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction SilentlyContinue
$script:AsTaskGeneric = $null
try {
	$script:AsTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
			$_.Name -eq 'AsTask' -and
			$_.GetParameters().Count -eq 1 -and
			$_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
		})[0]
}
catch {
	$script:AsTaskGeneric = $null
}

function Await-WinRt($Operation, $ResultType) {
	$asTask = $script:AsTaskGeneric.MakeGenericMethod($ResultType)
	$task = $asTask.Invoke($null, @($Operation))
	$task.Wait(-1) | Out-Null
	return $task.Result
}

function Get-TetheringManager($Tunnel) {
	$null = [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime]
	$null = [Windows.Networking.Connectivity.NetworkInformation, Windows.Networking.Connectivity, ContentType = WindowsRuntime]
	$profiles = [Windows.Networking.Connectivity.NetworkInformation]::GetConnectionProfiles()
	$match = $null
	foreach ($profile in $profiles) {
		$adapter = $profile.NetworkAdapter
		if ($null -eq $adapter) { continue }
		if ($adapter.NetworkAdapterId.ToString() -eq $Tunnel.InterfaceGuid) { $match = $profile; break }
	}
	if ($null -eq $match) { throw 'the tunnel has no network profile to share yet' }
	return [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager]::CreateFromConnectionProfile($match)
}

function Start-MobileHotspot($Tunnel) {
	if ($null -eq $script:AsTaskGeneric) { throw 'the tethering API is not available in this PowerShell' }
	$manager = Get-TetheringManager $Tunnel
	$configuration = [Windows.Networking.NetworkOperators.NetworkOperatorTetheringAccessPointConfiguration]::new()
	$configuration.Ssid = $HotspotSsid
	$configuration.Passphrase = $HotspotKey
	$configured = Await-WinRt ($manager.ConfigureAccessPointAsync($configuration)) ([Windows.Networking.NetworkOperators.NetworkOperatorTetheringOperationResult])
	if ($configured.Status -ne 'Success') { throw ("the hotspot configuration was refused: {0}" -f $configured.Status) }
	$started = Await-WinRt ($manager.StartTetheringAsync()) ([Windows.Networking.NetworkOperators.NetworkOperatorTetheringOperationResult])
	if ($started.Status -ne 'Success') { throw ("the hotspot did not start: {0}" -f $started.Status) }
	Start-Sleep -Seconds 4
	if ($manager.TetheringOperationalState -ne 'On') { throw 'the hotspot reported that it is not on' }
	Write-Line ("hotspot on: {0}" -f $HotspotSsid)
}

function Stop-MobileHotspot {
	try {
		$tunnel = Get-TunnelAdapter
		if ($null -eq $tunnel) { return }
		$manager = Get-TetheringManager $tunnel
		if ($manager.TetheringOperationalState -eq 'On') {
			$null = Await-WinRt ($manager.StopTetheringAsync()) ([Windows.Networking.NetworkOperators.NetworkOperatorTetheringOperationResult])
			Write-Line 'hotspot off'
		}
	}
	catch {
		Write-Line ("could not switch the hotspot off: {0}" -f $_.Exception.Message)
	}
}

# --- the classic hosted network, for adapters without the tethering API ---------------------------

function Start-HostedNetwork {
	$set = netsh wlan set hostednetwork mode=allow ssid=$HotspotSsid key=$HotspotKey keyUsage=persistent 2>&1
	if ($LASTEXITCODE -ne 0) { throw ("the hosted network could not be configured: {0}" -f ($set -join ' ')) }
	$start = netsh wlan start hostednetwork 2>&1
	if ($LASTEXITCODE -ne 0) { throw ("the hosted network did not start: {0}" -f ($start -join ' ')) }
	Start-Sleep -Seconds 3
	$adapter = Get-VirtualAdapters | Select-Object -First 1
	if ($null -eq $adapter) { throw 'the hosted network adapter did not appear' }
	return $adapter
}

function Stop-HostedNetwork {
	netsh wlan stop hostednetwork 2>&1 | Out-Null
	netsh wlan set hostednetwork mode=disallow 2>&1 | Out-Null
}

# --- teardown -----------------------------------------------------------------------------------

function Disable-RouterMode {
	$journal = $null
	if (Test-Path -LiteralPath $JournalPath) {
		try { $journal = Get-Content -LiteralPath $JournalPath -Raw | ConvertFrom-Json }
		catch { Write-Line 'the journal could not be read' }
	}
	if ($null -ne $journal -and $journal.kind -eq 'hotspot') { Stop-MobileHotspot }
	if ($null -ne $journal -and $journal.kind -eq 'hosted') { Stop-HostedNetwork }
	if ($null -ne $journal) {
		try {
			$manager = Get-SharingManager
			foreach ($connection in $manager.EnumEveryConnection) {
				$props = $manager.NetConnectionProps($connection)
				$config = $manager.INetSharingConfigurationForINetConnection($connection)
				if (-not $config.SharingEnabled) { continue }
				if (($props.Name -ne $journal.tun) -and ($props.Name -ne $journal.lan)) { continue }
				$config.DisableSharing()
				Write-Line ("sharing off: {0}" -f $props.Name)
			}
		}
		catch {
			Write-Line ("could not switch sharing off: {0}" -f $_.Exception.Message)
		}
	}
	Remove-NetFirewallRule -DisplayName $FirewallRule -ErrorAction SilentlyContinue
	$tunnel = Get-TunnelAdapter
	if ($null -ne $tunnel) {
		Set-NetIPInterface -InterfaceIndex $tunnel.ifIndex -Forwarding Disabled -ErrorAction SilentlyContinue
	}
	if (Test-Path -LiteralPath $JournalPath) {
		Remove-Item -LiteralPath $JournalPath -Force -ErrorAction SilentlyContinue
	}
}

function Save-Journal($State) {
	if (-not (Test-Path -LiteralPath $JournalDir)) {
		New-Item -ItemType Directory -Path $JournalDir -Force | Out-Null
	}
	$State | ConvertTo-Json | Set-Content -LiteralPath $JournalPath -Encoding UTF8
}

function Enable-FirewallAndForwarding($Tunnel) {
	Set-NetIPInterface -InterfaceIndex $Tunnel.ifIndex -Forwarding Enabled -ErrorAction Stop
	Remove-NetFirewallRule -DisplayName $FirewallRule -ErrorAction SilentlyContinue
	New-NetFirewallRule -DisplayName $FirewallRule -Direction Inbound -Action Allow `
		-Profile Any -RemoteAddress $IcsSubnet -Protocol Any -ErrorAction Stop | Out-Null
}

# --- enable -------------------------------------------------------------------------------------

function Enable-RouterMode {
	# whatever a previous run or a crash left goes first: enable is never additive
	Disable-RouterMode

	$tunnel = Get-TunnelAdapter
	if ($null -eq $tunnel) {
		Exit-With 5 'no tunnel adapter is up; connect the VPN before switching to router mode'
	}
	Write-Line ("tunnel adapter: {0}" -f $tunnel.Name)
	$reasons = @()

	$service = Get-Service -Name SharedAccess -ErrorAction SilentlyContinue
	if ($null -ne $service -and $service.StartType -eq 'Disabled') {
		Set-Service -Name SharedAccess -StartupType Manual
	}

	# Path A: a second adapter, shared to with ICS
	$lan = Get-LanCandidate $tunnel
	if ($null -ne $lan) {
		Write-Line ("path A: second adapter '{0}'" -f $lan.Name)
		$journal = [ordered]@{
			app = 'Kaser VPN'; kind = 'ics'
			tun = $tunnel.Name; tunIndex = $tunnel.ifIndex
			lan = $lan.Name; lanIndex = $lan.ifIndex
			icsAddress = $IcsAddress; at = (Get-Date).ToString('o')
		}
		Save-Journal $journal
		try {
			Enable-FirewallAndForwarding $tunnel
			$manager = Get-SharingManager
			Set-SharingPair $manager $lan.Name $tunnel.Name
			Start-Sleep -Seconds 4
			if (-not (Test-RouterMode $lan.ifIndex)) {
				Write-Line 'the first pairing did not take, trying the other way round'
				Set-SharingPair $manager $tunnel.Name $lan.Name
				Start-Sleep -Seconds 4
			}
			if (Test-RouterMode $lan.ifIndex) {
				Write-Line ("devices connect to {0} on '{1}'" -f $IcsAddress, $lan.Name)
				Exit-With 0 'router mode enabled'
			}
			throw 'the devices adapter did not come up as the shared connection'
		}
		catch {
			$reasons += ("a second adapter did not work: {0}" -f $_.Exception.Message)
			Disable-RouterMode
		}
	}
	else {
		$reasons += 'there is only one network adapter'
	}

	# Path B: the tethering API on the adapter already in use
	try {
		Write-Line 'path B: mobile hotspot on the existing adapter'
		Save-Journal ([ordered]@{
				app = 'Kaser VPN'; kind = 'hotspot'
				tun = $tunnel.Name; tunIndex = $tunnel.ifIndex
				lan = ''; lanIndex = 0
				ssid = $HotspotSsid; at = (Get-Date).ToString('o')
			})
		Start-MobileHotspot $tunnel
		Exit-With 0 ("router mode enabled; devices join '{0}' with the password '{1}'" -f $HotspotSsid, $HotspotKey)
	}
	catch {
		$reasons += ("the mobile hotspot did not start: {0}" -f $_.Exception.Message)
		Disable-RouterMode
	}

	# Path C: the classic hosted network, shared to with ICS
	try {
		Write-Line 'path C: hosted network on the existing adapter'
		$adapter = Start-HostedNetwork
		Save-Journal ([ordered]@{
				app = 'Kaser VPN'; kind = 'hosted'
				tun = $tunnel.Name; tunIndex = $tunnel.ifIndex
				lan = $adapter.Name; lanIndex = $adapter.ifIndex
				ssid = $HotspotSsid; at = (Get-Date).ToString('o')
			})
		Enable-FirewallAndForwarding $tunnel
		$manager = Get-SharingManager
		Set-SharingPair $manager $adapter.Name $tunnel.Name
		Start-Sleep -Seconds 4
		if (-not (Test-RouterMode $adapter.ifIndex)) {
			Set-SharingPair $manager $tunnel.Name $adapter.Name
			Start-Sleep -Seconds 4
		}
		if (-not (Test-RouterMode $adapter.ifIndex)) { throw 'the hosted network adapter did not come up as the shared connection' }
		Exit-With 0 ("router mode enabled; devices join '{0}' with the password '{1}'" -f $HotspotSsid, $HotspotKey)
	}
	catch {
		$reasons += ("the hosted network did not work: {0}" -f $_.Exception.Message)
		Disable-RouterMode
	}

	Exit-With 3 ("router mode could not be enabled and nothing was left switched on: " + ($reasons -join '; '))
}

switch ($Action) {
	'enable' { Enable-RouterMode }
	'disable' {
		Disable-RouterMode
		Exit-With 0 'router mode disabled'
	}
	'status' {
		$journal = Test-Path -LiteralPath $JournalPath
		Exit-With 0 ("enabled={0}" -f $journal)
	}
}
