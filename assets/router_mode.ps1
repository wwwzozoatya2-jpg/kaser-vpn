<#
Kaser VPN - "Router (whole network)" mode on Windows.

The tunnel itself is the app's normal VPN (a TUN adapter). This script makes Windows carry the
traffic of the other devices on a second network adapter into that tunnel, so they need no proxy
address typed in and no client app installed:

  * Windows' own Internet Connection Sharing is the NAT: it hands the devices a DHCP lease, answers
    their DNS and forwards their traffic, and it is one call to switch off again.
  * The tunnel adapter is the connection that provides the internet; the second adapter is the one
    the devices are plugged into.
  * IP forwarding is switched on for the tunnel adapter, and a firewall rule allows the devices'
    subnet in.

Guard: everything it turns on is written to a journal in %ProgramData%\KaserVPN BEFORE it is
applied. On any error, on -Action disable, and on the next launch (the app calls enable again, and
enable starts by tearing down whatever a previous run left) the journal is replayed in reverse and
the second adapter goes back to DHCP.

Exit codes: 0 ok, 2 administrator permission refused, 3 no second adapter, 4 verification failed
(rolled back), 5 other failure (rolled back).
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

function Get-InternetIndexes {
	$configs = @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $null -ne $_.IPv4DefaultGateway })
	$indexes = @()
	foreach ($config in $configs) { $indexes += $config.InterfaceIndex }
	return $indexes
}

function Get-LanCandidate($Tunnel) {
	$internet = Get-InternetIndexes
	$candidates = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
			$_.Status -eq 'Up' -and
			$_.ifIndex -ne $Tunnel.ifIndex -and
			($internet -notcontains $_.ifIndex)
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

function Test-RouterMode([int]$LanIndex) {
	$service = Get-Service -Name SharedAccess -ErrorAction SilentlyContinue
	if ($null -eq $service -or $service.Status -ne 'Running') { return $false }
	$address = @(Get-NetIPAddress -InterfaceIndex $LanIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
			Where-Object { $_.IPAddress -eq $IcsAddress })
	return ($address.Count -gt 0)
}

function Disable-RouterMode {
	$tunnelName = $null
	$lanName = $null
	if (Test-Path -LiteralPath $JournalPath) {
		try {
			$journal = Get-Content -LiteralPath $JournalPath -Raw | ConvertFrom-Json
			$tunnelName = $journal.tun
			$lanName = $journal.lan
		}
		catch {
			Write-Line 'the journal could not be read, falling back to the adapters themselves'
		}
	}
	try {
		$manager = Get-SharingManager
		foreach ($connection in $manager.EnumEveryConnection) {
			$props = $manager.NetConnectionProps($connection)
			$config = $manager.INetSharingConfigurationForINetConnection($connection)
			if (-not $config.SharingEnabled) { continue }
			$isOurs = ($props.Name -eq $tunnelName) -or ($props.Name -eq $lanName)
			if (-not $isOurs) { continue }
			$config.DisableSharing()
			Write-Line ("sharing off: {0}" -f $props.Name)
		}
	}
	catch {
		Write-Line ("could not switch sharing off: {0}" -f $_.Exception.Message)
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

function Enable-RouterMode {
	# whatever a previous run left, or a crash left, goes first: enable is never additive
	Disable-RouterMode

	$tunnel = Get-TunnelAdapter
	if ($null -eq $tunnel) {
		Exit-With 5 'no tunnel adapter is up; connect the VPN before switching to router mode'
	}
	Write-Line ("tunnel adapter: {0}" -f $tunnel.Name)

	$lan = Get-LanCandidate $tunnel
	if ($null -eq $lan) {
		Exit-With 3 'router mode needs a second network adapter for the other devices (an Ethernet port or a second Wi-Fi adapter); this PC has only the one it uses for the internet'
	}
	Write-Line ("devices adapter: {0}" -f $lan.Name)

	$service = Get-Service -Name SharedAccess -ErrorAction SilentlyContinue
	if ($null -eq $service) {
		Exit-With 5 'the Internet Connection Sharing service is not installed on this copy of Windows'
	}
	if ($service.StartType -eq 'Disabled') {
		Set-Service -Name SharedAccess -StartupType Manual
	}

	# journal first: a half-applied state always has something to replay
	if (-not (Test-Path -LiteralPath $JournalDir)) {
		New-Item -ItemType Directory -Path $JournalDir -Force | Out-Null
	}
	$state = [ordered]@{
		app        = 'Kaser VPN'
		tun        = $tunnel.Name
		tunIndex   = $tunnel.ifIndex
		lan        = $lan.Name
		lanIndex   = $lan.ifIndex
		icsAddress = $IcsAddress
		at         = (Get-Date).ToString('o')
	}
	$state | ConvertTo-Json | Set-Content -LiteralPath $JournalPath -Encoding UTF8

	try {
		Set-NetIPInterface -InterfaceIndex $tunnel.ifIndex -Forwarding Enabled -ErrorAction Stop
		Remove-NetFirewallRule -DisplayName $FirewallRule -ErrorAction SilentlyContinue
		New-NetFirewallRule -DisplayName $FirewallRule -Direction Inbound -Action Allow `
			-Profile Any -RemoteAddress $IcsSubnet -Protocol Any -ErrorAction Stop | Out-Null

		$manager = Get-SharingManager
		Set-SharingPair $manager $lan.Name $tunnel.Name
		Start-Sleep -Seconds 4
		if (-not (Test-RouterMode $lan.ifIndex)) {
			# the two sharing types are easy to have the wrong way round: try the other pairing
			Write-Line 'the first pairing did not take, trying the other way round'
			Set-SharingPair $manager $tunnel.Name $lan.Name
			Start-Sleep -Seconds 4
		}
		if (-not (Test-RouterMode $lan.ifIndex)) {
			throw 'the devices adapter did not come up as the shared connection'
		}
	}
	catch {
		$reason = $_.Exception.Message
		Disable-RouterMode
		Exit-With 4 ("router mode could not be enabled, so it was switched off again: {0}" -f $reason)
	}

	$summary = @(Get-NetIPAddress -InterfaceIndex $lan.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
			Where-Object { $_.IPAddress -eq $IcsAddress })
	Write-Line ("devices connect to {0} on '{1}' and are routed through the tunnel" -f $IcsAddress, $lan.Name)
	Exit-With 0 'router mode enabled'
}

switch ($Action) {
	'enable' { Enable-RouterMode }
	'disable' {
		Disable-RouterMode
		Exit-With 0 'router mode disabled'
	}
	'status' {
		$journal = Test-Path -LiteralPath $JournalPath
		$service = Get-Service -Name SharedAccess -ErrorAction SilentlyContinue
		$running = ($null -ne $service) -and ($service.Status -eq 'Running')
		Write-Output ("journal={0} sharedaccess={1}" -f $journal, $running)
		Exit-With 0 ("enabled={0}" -f $journal)
	}
}
