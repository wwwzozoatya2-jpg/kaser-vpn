"""Make the family block hold under the two things that can walk around it.

Applied to the core checkout at build time, after the other Kaser patches. Every anchor below must
match exactly; a miss exits non-zero so the build can never proceed with a half-applied patch.

Three changes, all in the config the core builds for the app:

1. The two family lists are refreshed every 12 hours instead of every 5 days. Every other remote
   rule-set keeps the 5 days it shipped with: each refresh is a download over the connection the
   tunnel is already paying for, and only the family lists go stale in a way that matters.
2. A DNS query of type 65 (HTTPS, the SVCB record) is refused. That record carries the
   encrypted-client-hello keys, and a browser holding them hides the name it connects to, which is
   exactly what the family rules match on.
3. The big public DNS-over-HTTPS endpoints are refused by name. A browser answering its own
   lookups keeps this resolver, and so the family list, out of the path.

Both refusals use REFUSED rather than a silent drop, so a client falls back to a plain lookup here
instead of failing outright.
"""
import pathlib


def patch(path, pairs):
    p = pathlib.Path(path)
    t = p.read_text()
    for old, new in pairs:
        if old not in t:
            raise SystemExit("pattern not found in %s: %r" % (path, old[:70]))
        if t.count(old) != 1:
            raise SystemExit("pattern is not unique in %s: %r" % (path, old[:70]))
        t = t.replace(old, new, 1)
    p.write_text(t)
    print("patched", path)


# 1. Twelve hours for the family lists, five days for everything else.
patch("v2/config/route_rules.go", [
    (
        "\t\t\tURL:            url,\n"
        "\t\t\tUpdateInterval: badoption.Duration(5 * time.Hour * 24),\n",
        "\t\t\tURL:            url,\n"
        "\t\t\tUpdateInterval: ruleSetUpdateInterval(url),\n",
    ),
])

p = pathlib.Path("v2/config/route_rules.go")
p.write_text(p.read_text() + '''
// ruleSetUpdateInterval is how often a remote rule-set is fetched again. The family lists are the
// reason this is not one number: a week-old family list is a week of new sites missing, so those
// two are refreshed twice a day. Every other list keeps the five days the app shipped with, since
// each refresh is a download over the connection the tunnel is already paying for.
func ruleSetUpdateInterval(url string) badoption.Duration {
	if strings.Contains(url, "/adult.srs") || strings.Contains(url, "/adult-exact.json") {
		return badoption.Duration(12 * time.Hour)
	}
	return badoption.Duration(5 * time.Hour * 24)
}
''')
print("appended ruleSetUpdateInterval to v2/config/route_rules.go")

# 2 and 3. The two refusals, placed before any app rule can route a query elsewhere.
patch("v2/config/builder.go", [
    (
        "\trejectDnsAction := option.DNSRuleAction{\n"
        "\t\tAction: C.RuleActionTypePredefined,\n"
        "\t\tPredefinedOptions: option.DNSRouteActionPredefined{\n"
        "\t\t\tRcode: &rejectRCode,\n"
        "\t\t},\n"
        "\t}\n"
        "\tif useAppRules {\n",
        "\trejectDnsAction := option.DNSRuleAction{\n"
        "\t\tAction: C.RuleActionTypePredefined,\n"
        "\t\tPredefinedOptions: option.DNSRouteActionPredefined{\n"
        "\t\t\tRcode: &rejectRCode,\n"
        "\t\t},\n"
        "\t}\n"
        "\t// Kaser: the family block is only as strong as the resolver under it, so two things are\n"
        "\t// refused here, before any app rule can route them somewhere else. Type 65 is the HTTPS\n"
        "\t// record: it carries the encrypted-client-hello keys, and a browser holding them hides the\n"
        "\t// name it connects to, which is the one thing the family rules match on. The public\n"
        "\t// DNS-over-HTTPS endpoints are refused by name for the same reason: a browser answering\n"
        "\t// its own lookups keeps this resolver, and the family lists, out of the path.\n"
        "\tdnsRules = append(dnsRules, option.DefaultDNSRule{\n"
        "\t\tRawDefaultDNSRule: option.RawDefaultDNSRule{\n"
        "\t\t\tQueryType: badoption.Listable[option.DNSQueryType]{option.DNSQueryType(65)},\n"
        "\t\t},\n"
        "\t\tDNSRuleAction: rejectDnsAction,\n"
        "\t})\n"
        "\tdnsRules = append(dnsRules, option.DefaultDNSRule{\n"
        "\t\tRawDefaultDNSRule: option.RawDefaultDNSRule{\n"
        "\t\t\tDomain: []string{\n"
        "\t\t\t\t\"dns.google\",\n"
        "\t\t\t\t\"dns.google.com\",\n"
        "\t\t\t\t\"cloudflare-dns.com\",\n"
        "\t\t\t\t\"mozilla.cloudflare-dns.com\",\n"
        "\t\t\t\t\"one.one.one.one\",\n"
        "\t\t\t\t\"dns.adguard-dns.com\",\n"
        "\t\t\t\t\"dns.adguard.com\",\n"
        "\t\t\t\t\"dns.quad9.net\",\n"
        "\t\t\t\t\"doh.opendns.com\",\n"
        "\t\t\t\t\"doh.familyshield.opendns.com\",\n"
        "\t\t\t\t\"dns.nextdns.io\",\n"
        "\t\t\t\t\"doh.cleanbrowsing.org\",\n"
        "\t\t\t\t\"doh.family-filter.cleanbrowsing.org\",\n"
        "\t\t\t\t\"doh.pub\",\n"
        "\t\t\t\t\"dns.alidns.com\",\n"
        "\t\t\t\t\"doh.360.cn\",\n"
        "\t\t\t},\n"
        "\t\t},\n"
        "\t\tDNSRuleAction: rejectDnsAction,\n"
        "\t})\n"
        "\tif useAppRules {\n",
    ),
])
