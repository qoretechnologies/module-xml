# -*- mode: qore; indent-tabs-mode: nil -*-

/*  SsrfFilter.qc Copyright 2026 Qore Technologies, s.r.o.

    Permission is hereby granted, free of charge, to any person obtaining a
    copy of this software and associated documentation files (the "Software"),
    to deal in the Software without restriction, including without limitation
    the rights to use, copy, modify, merge, publish, distribute, sublicense,
    and/or sell copies of the Software, and to permit persons to whom the
    Software is furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in
    all copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
    FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
    DEALINGS IN THE SOFTWARE.
*/

#! Main namespace
public namespace WebContentUtil {

#! SSRF (Server-Side Request Forgery) protection
/** Default-deny URL filter that rejects requests targeting private, internal, or
    sensitive addresses.  Used by @ref WebContentUtil::WebCrawler "WebCrawler" to
    prevent a hostile or misconfigured site from being used to probe internal
    networks via crawled links.

    Blocked categories:
    - <b>IPv4 private ranges</b> (RFC 1918): 10/8, 172.16/12, 192.168/16
    - <b>IPv4 loopback</b>: 127/8
    - <b>IPv4 link-local</b>: 169.254/16 (includes cloud metadata endpoint 169.254.169.254)
    - <b>IPv4 CGNAT</b>: 100.64/10
    - <b>IPv4 "this network"</b>: 0/8
    - <b>IPv6 loopback</b>: ::1
    - <b>IPv6 unique local</b>: fc00::/7
    - <b>IPv6 link-local</b>: fe80::/10
    - <b>IPv6 with an IPv4 address</b>, such as \c &#58;&#58;ffff:0:0/96 (IPv4-mapped), NAT64 and 6to4: the IPv4
      checks apply
    - <b>Hostnames</b>: localhost, *.local, *.svc.cluster.local, *.cluster.local,
      kubernetes.default*, metadata.google.internal, metadata.azure.com
    - <b>Local-only schemes</b>: a \c file:// URL addresses the machine running the
      code, so one with no authority implies \c "localhost" (see
      @ref LocalSchemes)

    Hostname-based URLs are resolved to IPs via DNS and <b>all</b> returned addresses
    are checked — a hostname can resolve to multiple addresses, including a public
    address that redirects to a private one.

    @par Example
    @code{.py}
# Throws SSRF-BLOCKED unless allow_private is True
SsrfFilter::checkUrl("http://10.0.0.1/admin");

# Throws SSRF-BLOCKED — a file:// URL implies "localhost"
SsrfFilter::checkUrl("file:///etc/passwd");

# OK — public address
SsrfFilter::checkUrl("https://example.com/");

# OK — explicit opt-in for trusted internal use
SsrfFilter::checkUrl("http://localhost:8080/", {"allow_private": True});
    @endcode

    @since %WebContentUtil 1.0
*/
public class SsrfFilter {
    #! Returns a URL with any password masked, for messages; never throws
    /** @param url the URL, which might not be valid

        @return the URL without its password (see @ref Qore::get_safe_url() "get_safe_url()"); for a string that is not
        a valid URL, the text between the first \c ':' and the last \c '@' of its authority is replaced with
        \c "<masked>"
    */
    static string maskUrl(string url) {
        try {
            return get_safe_url(url);
        } catch (hash<ExceptionInfo> ex) {
            # not a URL that can be parsed
        }
        return regex_subst(url, "^([^:/?#]+://[^:/?#@]*):[^/?#]*@", "$1:<masked>@");
    }

    #! Hostname patterns that match well-known internal services
    /** These are checked as case-insensitive suffix or full matches before any DNS
        resolution, so even a public DNS entry that resolves to a private host won't
        slip through.
    */
    const InternalHostnamePatterns = (
        "localhost",
        "ip6-localhost",
        "ip6-loopback",
        ".local",                    # mDNS / Bonjour
        ".localdomain",
        ".svc.cluster.local",        # k8s service DNS
        ".cluster.local",            # k8s cluster DNS
        ".internal",                 # GCP / generic internal TLD
        "metadata.google.internal",  # GCP metadata
        "metadata.azure.com",        # Azure metadata (one of several)
    );

    #! URL schemes whose target is always the machine running the code
    /** RFC 8089 makes the authority component of a \c "file" URI optional, and an
        empty authority means the local machine.  A \c file:// URL therefore names
        a local target rather than an unknown one, and is validated as if its host
        were @ref LocalSchemeHost — blocked by default like any other loopback
        target, and permitted only with \c allow_private.
    */
    const LocalSchemes = {
        "file": True,
    };

    #! The host implied by a @ref LocalSchemes "local-only scheme"
    const LocalSchemeHost = "localhost";

    #! Returns True if the URL targets a private/internal address
    /** Performs both hostname pattern matching and DNS resolution.  Use this for
        a soft check; use @ref checkUrl() for an exception-throwing variant.

        @param url the URL to check
        @return True if the URL is private/internal (or unresolvable, conservatively)
    */
    static bool isPrivateUrl(string url) {
        try {
            hash<auto> parts = parse_url(url);
            *string host = SsrfFilter::getUrlHost(parts);
            if (!host.val()) {
                # No host means we can't validate — treat as private (conservative)
                return True;
            }
            return SsrfFilter::isHostPrivate(host);
        } catch (hash<ExceptionInfo> ex) {
            # Unparseable URL — treat as private (conservative)
            return True;
        }
    }

    #! Returns the host a parsed URL targets, resolving local-only schemes
    /** A @ref LocalSchemes "local-only scheme" carries no authority of its own, so
        its target is reported as @ref LocalSchemeHost rather than as an unknown
        host: the difference matters because "no host" is unvalidatable while
        "localhost" is a target the caller can reason about (and opt into with
        \c allow_private).

        @param parts a URL parsed by \c parse_url()

        @return the URL's host; @ref LocalSchemeHost for an authority-less
            local-only scheme; @ref nothing when the URL names no host at all
    */
    static *string getUrlHost(hash<auto> parts) {
        *string host = parts.host;
        if (host.val()) {
            return host;
        }
        if (SsrfFilter::isLocalScheme(parts.protocol)) {
            return LocalSchemeHost;
        }
        return NOTHING;
    }

    #! Returns True if a URL scheme always addresses the local machine
    /** @param scheme the URL scheme, without the \c "://" separator

        @return True if the scheme is one of @ref LocalSchemes
    */
    static bool isLocalScheme(*string scheme) {
        return scheme.val() ? LocalSchemes{scheme.lwr()} ?? False : False;
    }

    #! Resolve a URL's hostname and return a validated public IP for DNS pinning
    /** Performs the same SSRF check as @ref checkUrl() but ALSO returns the
        validated public IP address that the caller should use to fetch the
        resource.  Use this when you need to close the TOCTOU window between
        the SSRF check and the HTTP fetch — by pinning the resolved IP, you
        prevent DNS rebinding attacks where the attacker's DNS server flips
        the record between validation and fetch.

        Typical usage in a crawler:
        @code{.py}
*string pinned_ip = SsrfFilter::resolveAndValidate(url, {"allow_private": False});
if (pinned_ip) {
    # Replace the host in the URL with the IP, set Host header to the
    # original hostname, and fetch.  The HTTP client will connect to the
    # validated IP regardless of any DNS changes that happen later.
    string fetch_url = url with hostname replaced by pinned_ip;
    headers.Host = original_hostname;
    http.request(fetch_url, ..., headers);
}
        @endcode

        For HTTPS targets, the caller is responsible for SNI handling — the
        substituted IP would normally fail TLS hostname verification.  When
        using this for HTTPS, either:
        - Configure the HTTP client to use the original hostname for SNI/cert
          validation while connecting to the pinned IP, or
        - Accept the (small) TOCTOU window and use \c checkUrl() instead

        @param url the URL to validate
        @param opts validation options:
          - \c allow_private (bool, default \c False): allow private/internal targets
          - \c blocked_hostnames (\c *list&lt;string&gt;): additional hostnames to reject
        @return the first validated public IP from DNS resolution, suitable for
            DNS pinning; or @ref nothing if the host is already an IP literal
            (no pinning needed) or DNS resolution failed
        @throw SSRF-BLOCKED if the URL targets a blocked address and allow_private is not True
        @throw SSRF-BLOCKED-HOSTNAME if the URL targets an explicitly blocked hostname
    */
    static *string resolveAndValidate(string url, *hash<auto> opts) {

        hash<auto> parts;
        try {
            parts = parse_url(url);
        } catch (hash<ExceptionInfo> ex) {
            throw "SSRF-BLOCKED", sprintf("URL %y could not be parsed: %s: %s",
                SsrfFilter::maskUrl(url), ex.err, replace(ex.desc, url, SsrfFilter::maskUrl(url)));
        }
        *string host = SsrfFilter::getUrlHost(parts);
        if (!host.val()) {
            throw "SSRF-BLOCKED", sprintf("URL %y has no host", SsrfFilter::maskUrl(url));
        }

        SsrfFilter::checkHost(url, host, opts);

        # A local-only scheme addresses this machine, so there is no remote
        # address to pin; the target has already been validated above
        if (SsrfFilter::isLocalScheme(parts.protocol)) {
            return NOTHING;
        }

        # Already an IP literal — no pinning needed (caller can use the URL as-is)
        if (ip_address_type(host) != "invalid") {
            return NOTHING;
        }

        # Resolve via DNS, validate every returned address, and pin the first
        # public one for the caller to use.
        list<hash<auto>> addrs;
        try {
            addrs = getaddrinfo(host, NOTHING, AF_UNSPEC, AI_ADDRCONFIG);
        } catch (hash<ExceptionInfo> ex) {
            # DNS failure — let the HTTP client handle it (return NOTHING so
            # the caller falls back to the unpinned URL)
            return NOTHING;
        }
        if (!addrs) {
            return NOTHING;
        }
        # Validate all addresses and collect by type.  Prefer IPv4 for
        # the pinned result because IPv6 literal addresses in URLs require
        # bracket notation and many TLS clients set SNI to the IP literal
        # instead of the original hostname, causing handshake failures with
        # CDNs like Cloudflare that require hostname-based SNI.
        *string first_ipv4;
        *string first_ipv6;
        foreach hash<auto> a in (addrs) {
            *string addr = a.address;
            if (!addr.val()) {
                continue;
            }
            SsrfFilter::checkAddress(url, addr, opts);
            string addr_type = ip_address_type(addr);
            if (!first_ipv4 && addr_type == "IPv4") {
                first_ipv4 = addr;
            } else if (!first_ipv6 && addr_type == "IPv6") {
                first_ipv6 = addr;
            }
        }
        return first_ipv4 ?? first_ipv6;
    }

    #! Throws SSRF-BLOCKED if the URL targets a private/internal address
    /** @param url the URL to validate
        @param opts validation options:
          - \c allow_private (bool, default \c False): allow private/internal targets
          - \c blocked_hostnames (\c *list&lt;string&gt;): additional hostnames to reject
            (e.g., the host's own hostname/IP, the Qorus instance hostname)

        @throw SSRF-BLOCKED if the URL targets a blocked address and allow_private is not True, or if its host is not
        valid (see @ref isValidHost())
        @throw SSRF-BLOCKED-HOSTNAME if the URL targets an explicitly blocked hostname
    */
    static checkUrl(string url, *hash<auto> opts) {
        bool allow_private = opts.allow_private ?? False;

        hash<auto> parts;
        try {
            parts = parse_url(url);
        } catch (hash<ExceptionInfo> ex) {
            throw "SSRF-BLOCKED", sprintf("URL %y could not be parsed: %s: %s",
                SsrfFilter::maskUrl(url), ex.err, replace(ex.desc, url, SsrfFilter::maskUrl(url)));
        }

        *string host = SsrfFilter::getUrlHost(parts);
        if (!host.val()) {
            throw "SSRF-BLOCKED", sprintf("URL %y has no host", SsrfFilter::maskUrl(url));
        }

        SsrfFilter::checkHost(url, host, opts);

        if (allow_private) {
            return;
        }

        if (SsrfFilter::isHostPrivate(host)) {
            throw "SSRF-BLOCKED",
                sprintf("URL %y targets a private/internal address (host: %y)", SsrfFilter::maskUrl(url), host);
        }
    }

    #! Returns True if a host is an IP address or a plain hostname
    /** - An IPv4 address has four decimal numbers without leading zeros; an IPv6 address has no zone.
        - A hostname has at most 253 characters, not counting a final dot, in labels of 1 to 63 ASCII letters, digits,
          \c "-" and \c "_" that do not start or end with \c "-"; the last label is not a number, so that forms of
          addresses such as \c "127.1" are no hostnames. A name with other letters is given in its ASCII form
          (\c "xn--...").

        @param host the hostname or IP address, without brackets

        @since %WebContentUtil 1.2
    */
    static bool isValidHost(string host) {
        if (host =~ /\A[0-9.]*\z/) {
            return ip_address_type(host) == "IPv4" && host !~ /(\A|\.)0[0-9]/;
        }
        if (host.contains(":")) {
            return host =~ /\A[0-9A-Fa-f:.]+\z/ && ip_address_type(host) == "IPv6";
        }
        string name = host.endsWith(".") ? host.substr(0, host.size() - 1) : host;
        return name.size() <= 253
            && name =~ /\A([A-Za-z0-9_]([A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?\.)*[A-Za-z0-9_]([A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?\z/
            && name !~ /(\A|\.)([0-9]+|0[xX][0-9A-Fa-f]*)\z/;
    }

    #! Checks a host against the blocked hostnames and the private names and addresses, without a DNS lookup
    /** A final dot of the host, which makes a DNS name absolute, is ignored

        @param url the URL of the host, for the error message
        @param host the hostname or IP address
        @param opts validation options; see @ref checkUrl()

        @throw SSRF-BLOCKED if the host is an internal name or a private address and allow_private is not True, or if
        it is not valid (see @ref isValidHost())
        @throw SSRF-BLOCKED-HOSTNAME if the host is an explicitly blocked hostname

        @since %WebContentUtil 1.2
    */
    static checkHost(string url, string host, *hash<auto> opts) {
        if (!SsrfFilter::isValidHost(host)) {
            throw "SSRF-BLOCKED", sprintf("URL %y has an invalid host", SsrfFilter::maskUrl(url));
        }
        string name = SsrfFilter::normalizeHost(host);
        *list<string> blocked_hostnames = opts.blocked_hostnames;
        # Caller-supplied blocklist (case-insensitive exact match)
        if (blocked_hostnames && (select blocked_hostnames, SsrfFilter::normalizeHost($1) == name)) {
            throw "SSRF-BLOCKED-HOSTNAME",
                sprintf("URL %y targets explicitly-blocked hostname %y", SsrfFilter::maskUrl(url), host);
        }
        if (!(opts.allow_private ?? False) && (SsrfFilter::isPrivateHostname(name)
                || (ip_address_type(name) != "invalid" && SsrfFilter::isPrivateIp(name)))) {
            throw "SSRF-BLOCKED",
                sprintf("URL %y targets a private/internal address (host: %y)", SsrfFilter::maskUrl(url), host);
        }
    }

    #! Checks an address that a hostname resolved to
    /** @param url the URL of the host, for the error message
        @param address the IP address
        @param opts validation options; see @ref checkUrl(); an address in \c blocked_hostnames is rejected too

        @throw SSRF-BLOCKED if the address is private and allow_private is not True
        @throw SSRF-BLOCKED-HOSTNAME if the address is explicitly blocked

        @since %WebContentUtil 1.2
    */
    static checkAddress(string url, string address, *hash<auto> opts) {
        if (!(opts.allow_private ?? False) && SsrfFilter::isPrivateIp(address)) {
            throw "SSRF-BLOCKED",
                sprintf("URL %y resolves to private/reserved IP address %y", SsrfFilter::maskUrl(url), address);
        }
        string name = SsrfFilter::normalizeHost(address);
        if (opts.blocked_hostnames && (select opts.blocked_hostnames, SsrfFilter::normalizeHost($1) == name)) {
            throw "SSRF-BLOCKED-HOSTNAME",
                sprintf("URL %y resolves to explicitly-blocked address %y", SsrfFilter::maskUrl(url), address);
        }
    }

    #! Returns a host in the form in which hosts are compared
    /** A hostname is in lower case and without a final dot; an IPv6 address has one form, and is an IPv4 address if it
        stands for one

        @since %WebContentUtil 1.2
    */
    static string normalizeHost(string host) {
        if (ip_address_type(host) == "IPv6") {
            list<int> groups = SsrfFilter::parseIpv6(host);
            return SsrfFilter::getEmbeddedIpv4(groups) ?? (foldl $1 + ":" + $2, (map sprintf("%x", $1), groups));
        }
        host = host.lwr();
        return host.size() > 1 && host.endsWith(".") ? host.substr(0, host.size() - 1) : host;
    }

    #! Returns True if a hostname or IP address is private/internal
    /** Combines hostname pattern matching with DNS resolution + IP range checking.

        @param host hostname or IP address string
        @return True if the host is private/internal
    */
    static bool isHostPrivate(string host) {
        if (!SsrfFilter::isValidHost(host)) {
            return True;
        }
        # Pattern check first (catches localhost, k8s DNS, etc. without DNS lookup)
        if (SsrfFilter::isPrivateHostname(host)) {
            return True;
        }

        # If it parses as an IP literal, just check it directly
        if (ip_address_type(host) != "invalid") {
            return SsrfFilter::isPrivateIp(host);
        }

        # Otherwise resolve via DNS and check ALL returned addresses.
        # getaddrinfo() is a top-level function (in ql_lib.qpp).
        list<hash<auto>> addrs;
        try {
            addrs = getaddrinfo(host, NOTHING, AF_UNSPEC, AI_ADDRCONFIG);
        } catch (hash<ExceptionInfo> ex) {
            # DNS failure — treat as private (conservative; can't verify it's safe)
            return True;
        }
        if (!addrs) {
            return True;
        }
        foreach hash<auto> a in (addrs) {
            *string addr = a.address;
            if (addr.val() && SsrfFilter::isPrivateIp(addr)) {
                return True;
            }
        }
        return False;
    }

    #! Returns True if a hostname matches a known internal pattern
    /** Pattern matching only — does not perform DNS resolution.

        @param hostname the hostname to check (without scheme/port)
        @return True if the hostname matches an internal pattern
    */
    static bool isPrivateHostname(string hostname) {
        string h = SsrfFilter::normalizeHost(hostname);
        foreach string pat in (InternalHostnamePatterns) {
            if (pat[0] == ".") {
                # Suffix match for patterns starting with .
                if (h.endsWith(pat)) {
                    return True;
                }
            } else if (h == pat) {
                return True;
            } else if (pat.endsWith("*") && h.find(pat.substr(0, pat.size() - 1)) == 0) {
                # Trailing-wildcard match (e.g., kubernetes.default*)
                return True;
            }
        }
        return False;
    }

    #! Returns True if an IP address string is in a blocked SSRF range
    /** @param ip the IP address (IPv4 or IPv6 textual form)
        @return True if the address is in a blocked range
    */
    static bool isPrivateIp(string ip) {
        string type = ip_address_type(ip);
        if (type == "IPv4") {
            return SsrfFilter::isPrivateIpv4(ip);
        }
        if (type == "IPv6") {
            return SsrfFilter::isPrivateIpv6(ip);
        }
        # Unparseable — treat as private
        return True;
    }

    #! IPv4-specific blocked range check
    /** Blocked: 10/8, 172.16/12, 192.168/16, 127/8, 169.254/16, 100.64/10, 0/8

        @param ip valid IPv4 textual address
        @return True if blocked
    */
    private static bool isPrivateIpv4(string ip) {
        list<string> octets = ip.split(".");
        if (octets.size() != 4) {
            return True;
        }
        int o0 = octets[0].toInt();
        int o1 = octets[1].toInt();

        # 0.0.0.0/8 — "this network"
        if (o0 == 0) {
            return True;
        }
        # 10.0.0.0/8 — RFC 1918
        if (o0 == 10) {
            return True;
        }
        # 100.64.0.0/10 — CGNAT (RFC 6598)
        if (o0 == 100 && o1 >= 64 && o1 <= 127) {
            return True;
        }
        # 127.0.0.0/8 — loopback
        if (o0 == 127) {
            return True;
        }
        # 169.254.0.0/16 — link-local (includes 169.254.169.254 cloud metadata)
        if (o0 == 169 && o1 == 254) {
            return True;
        }
        # 172.16.0.0/12 — RFC 1918
        if (o0 == 172 && o1 >= 16 && o1 <= 31) {
            return True;
        }
        # 192.168.0.0/16 — RFC 1918
        if (o0 == 192 && o1 == 168) {
            return True;
        }
        # 192.0.0.0/24, 192.0.2.0/24, 198.18.0.0/15, 198.51.100.0/24, 203.0.113.0/24,
        # 224.0.0.0/4 (multicast), 240.0.0.0/4 (reserved) — also unsafe but less common
        if (o0 == 192 && o1 == 0) {
            return True;
        }
        if (o0 == 198 && (o1 == 18 || o1 == 19 || o1 == 51)) {
            return True;
        }
        if (o0 == 203 && o1 == 0) {
            return True;
        }
        if (o0 >= 224) {
            return True;
        }
        return False;
    }

    #! IPv6-specific blocked range check
    /** Blocked: fc00::/7 (ULA), fe80::/10 (link-local), fec0::/10 (site-local), ff00::/8 (multicast), 2001::/32 (Teredo),
        2001:db8::/32 (documentation), 5f00::/16 (segment routing), 64:ff9b:1::/48 (local-use NAT64), and the
        addresses that carry a blocked IPv4 address, such as \c &#58;&#58;ffff:0:0/96 (IPv4-mapped); see
        @ref getEmbeddedIpv4(). ::1 (loopback) and :: are among the latter.

        @param ip valid IPv6 textual address
        @return True if blocked
    */
    private static bool isPrivateIpv6(string ip) {
        list<int> g = SsrfFilter::parseIpv6(ip);
        if (*string ipv4 = SsrfFilter::getEmbeddedIpv4(g)) {
            return SsrfFilter::isPrivateIpv4(ipv4);
        }
        return (g[0] & 0xfe00) == 0xfc00
            || (g[0] & 0xff80) == 0xfe80
            || (g[0] & 0xff00) == 0xff00
            || (g[0] == 0x2001 && (!g[1] || g[1] == 0xdb8)) || g[0] == 0x5f00
            || (g[0] == 0x64 && g[1] == 0xff9b && g[2] == 1);
    }

    #! Returns the eight 16-bit groups of an IPv6 address in any of its textual forms
    private static list<int> parseIpv6(string ip) {
        # without a zone ID
        ip = regex_subst(ip, "%.*$", "");
        # an IPv4 address at the end is two groups
        if (*list<*string> m = (ip =~ x/^(.*:)([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$/)) {
            ip = sprintf("%s%x:%x", m[0], m[1].toInt() * 256 + m[2].toInt(), m[3].toInt() * 256 + m[4].toInt());
        }
        code<list<int>(string)> parse = list<int> sub (string str) {
            return cast<list<int>>(map strtoint($1, 16), str.split(":"), $1.val());
        };
        int pos = ip.find("::");
        if (pos < 0) {
            return parse(ip);
        }
        list<int> head = parse(ip.substr(0, pos));
        list<int> tail = parse(ip.substr(pos + 2));
        while (head.size() + tail.size() < 8) {
            head += 0;
        }
        return head + tail;
    }

    #! Returns the IPv4 address that an IPv6 address stands for
    /** @param g the groups of the address

        @return the address in \c ::/96 (IPv4-compatible), \c ::ffff:0:0/96 (IPv4-mapped), \c ::ffff:0:0:0/96
        (IPv4-translated), \c 64:ff9b::/96 (NAT64) or \c 2002::/16 (6to4); @ref nothing for any other address
    */
    private static *string getEmbeddedIpv4(list<int> g) {
        code<string(int, int)> make = string sub (int high, int low) {
            return sprintf("%d.%d.%d.%d", high >> 8, high & 0xff, low >> 8, low & 0xff);
        };
        if (g[0] == 0x2002) {
            return make(g[1], g[2]);
        }
        bool zero = !g[2] && !g[3];
        if (zero && ((!g[0] && !g[1] && ((!g[4] && (!g[5] || g[5] == 0xffff)) || (g[4] == 0xffff && !g[5])))
                || (g[0] == 0x64 && g[1] == 0xff9b && !g[4] && !g[5]))) {
            return make(g[6], g[7]);
        }
        return NOTHING;
    }
}

} # namespace WebContentUtil
