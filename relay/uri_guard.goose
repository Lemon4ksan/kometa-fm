// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure Redirect Fence: SSRF host checks, redirect-loop history, and shared text helpers.
namespace kometa_relay;

// Lowercases one ASCII uppercase byte; leaves non-ASCII bytes unchanged.
inline fn relay_ascii_lower(c: u8) -> u8 {
    return if c >= 'A' && c <= 'Z' { c + 32 } else { c };
}

// Compares two byte slices ignoring ASCII case.
fn relay_eq_ci(a: const u8[:], b: const u8[:]) -> bool {
    guard a.len == b.len else { return false; }
    for ch, i in a {
        if relay_ascii_lower(ch) != relay_ascii_lower(b[i]) {
            return false;
        }
    }
    return true;
}

// Returns true when `s` starts with `prefix` ignoring ASCII case.
fn relay_starts_with_ci(s: const u8[:], prefix: const u8[:]) -> bool {
    guard s.len >= prefix.len else { return false; }
    return relay_eq_ci(s[..prefix.len], prefix);
}

// Trims leading and trailing ASCII spaces, tabs, CR, and LF bytes.
fn relay_trim_ws(s: const u8[:]) -> const u8[:] {
    var lo: i64 = 0;
    var hi = s.len;
    while lo < hi && (s[lo] == ' ' || s[lo] == '\t' || s[lo] == '\r' || s[lo] == '\n') {
        lo += 1;
    }
    while hi > lo && (s[hi - 1] == ' ' || s[hi - 1] == '\t' || s[hi - 1] == '\r' || s[hi - 1] == '\n') {
        hi -= 1;
    }
    return s[lo..hi];
}

// Clamps `s` to at most `max_bytes` without splitting a multi-byte UTF-8 sequence.
// Invariant(RFC-3629): walks back to the lead byte and verifies the full encoded
// width fits within `max_bytes`. Cost: backing up only over 0x80..0xBF leaves
// a truncated lead byte whose sequence overruns `max_bytes`.
fn relay_utf8_clamp(s: const u8[:], max_bytes: i64) -> const u8[:] {
    guard max_bytes > 0 else { return s[..0]; }
    if s.len <= max_bytes { return s; }
    var end = max_bytes;
    while end > 0 && (s[end] & 0xC0) == 0x80 {
        end -= 1;
    }
    guard end > 0 else { return s[..0]; }
    let lead = s[end];
    let need: i64 = if (lead & 0x80) == 0 {
        1
    } else if (lead & 0xE0) == 0xC0 {
        2
    } else if (lead & 0xF0) == 0xE0 {
        3
    } else if (lead & 0xF8) == 0xF0 {
        4
    } else {
        1
    };
    if end + need <= max_bytes {
        return s[..min(s.len, end + need)];
    }
    return s[..end];
}

// Computes an ASCII-case-folded FNV-1a 64-bit digest for redirect-loop tracking.
fn relay_fnv1a_ci(s: const u8[:]) -> u64 {
    var h: u64 = 0xCBF2_9CE4_8422_2325;
    for b in s {
        h ^= relay_ascii_lower(b);
        h *= 0x0000_0100_0000_01B3;
    }
    return h;
}

fn relay_parse_u8_octet(s: const u8[:]) -> u32, bool {
    guard s.len > 0 && s.len <= 3 else { return 0, false; }
    var acc: u32 = 0;
    for b in s {
        guard b >= '0' && b <= '9' else { return 0, false; }
        acc = acc * 10 + (b - '0');
    }
    guard acc <= 255 else { return 0, false; }
    return acc, true;
}

fn relay_parse_ipv4(host: const u8[:]) -> u32[4], bool {
    var octs:  u32[4] = [0; 4];
    var start: i64    = 0;
    var part:  i64    = 0;
    for b, i in host {
        if b == '.' {
            guard part < 3 else { return octs, false; }
            let v, ok = relay_parse_u8_octet(host[start..i]);
            guard ok else { return octs, false; }
            octs[part] = v;
            part += 1;
            start = i + 1;
        }
    }
    guard part == 3 else { return octs, false; }
    let last, ok_last = relay_parse_u8_octet(host[start..]);
    guard ok_last else { return octs, false; }
    octs[3] = last;
    return octs, true;
}

fn relay_is_blocked_v4(o: u32[4]) -> SecurityReason {
    if o[0] == 127 || (o[0] == 0 && o[1] == 0 && o[2] == 0 && o[3] == 0) || o[0] == 0 {
        return SecurityReason.LocalHostBlocked;
    }
    if o[0] == 10
        || (o[0] == 172 && o[1] >= 16 && o[1] <= 31)
        || (o[0] == 192 && o[1] == 168)
        || (o[0] == 169 && o[1] == 254)
        || (o[0] == 100 && o[1] >= 64 && o[1] <= 127)
    {
        return SecurityReason.PrivateIpBlocked;
    }
    return SecurityReason.None;
}

// Classifies loopback, unspecified, RFC1918, CGNAT, link-local, and IPv4-mapped IPv6 hosts.
// Defense(SSRF): strips IPv6 brackets and checks `::ffff:` mapped dotted quads before
// allowing redirects. Cost: attackers redirect public URLs to `[::ffff:127.0.0.1]` or
// `169.254.169.254` to reach host-local metadata services.
fn relay_classify_host_security(raw_host: const u8[:]) -> SecurityReason {
    var h = raw_host;
    if h.len >= 2 && h[0] == '[' && h[h.len - 1] == ']' {
        h = h[1..(h.len - 1)];
    }
    guard h.len > 0 else { return SecurityReason.InvalidUri; }

    if relay_eq_ci(h, "localhost") || h == "::1" || h == "::" || h == "0:0:0:0:0:0:0:1" || h == "0:0:0:0:0:0:0:0" {
        return SecurityReason.LocalHostBlocked;
    }
    if h.len >= 10 && relay_eq_ci(h[..10], "localhost.") {
        return SecurityReason.LocalHostBlocked;
    }
    if relay_starts_with_ci(h, "::ffff:") {
        let mapped = h[7..];
        let octs, ok4 = relay_parse_ipv4(mapped);
        if ok4 {
            return relay_is_blocked_v4(octs);
        }
        return SecurityReason.PrivateIpBlocked;
    }
    let octs, ok4 = relay_parse_ipv4(h);
    if ok4 {
        return relay_is_blocked_v4(octs);
    }
    if relay_starts_with_ci(h, "fc") || relay_starts_with_ci(h, "fd") || relay_starts_with_ci(h, "fe80:") {
        return SecurityReason.PrivateIpBlocked;
    }
    return SecurityReason.None;
}

// Extracts the host span from an `http://` or `https://` URI, rejecting control bytes and userinfo `@`.
fn relay_extract_host(uri: const u8[:]) -> i64, i64, SecurityReason {
    guard uri.len > 0 && uri.len <= RELAY_URI_MAX_LEN else {
        return 0, 0, SecurityReason.InvalidUri;
    }
    for b in uri {
        if b <= 0x20 || b == 0x7F {
            return 0, 0, SecurityReason.InvalidUri;
        }
    }
    var auth_start: i64 = 0;
    if relay_starts_with_ci(uri, "http://") {
        auth_start = 7;
    } else if relay_starts_with_ci(uri, "https://") {
        auth_start = 8;
    } else {
        return 0, 0, SecurityReason.InvalidScheme;
    }
    var auth_end = uri.len;
    for i in auth_start..uri.len {
        let b = uri[i];
        if b == '/' || b == '?' || b == '#' {
            auth_end = i;
            break;
        }
        if b == '@' {
            return 0, 0, SecurityReason.InvalidUri;
        }
    }
    guard auth_end > auth_start else { return 0, 0, SecurityReason.InvalidUri; }

    if uri[auth_start] == '[' {
        var rb: i64 = -1;
        for i in auth_start..auth_end {
            if uri[i] == ']' {
                rb = i;
                break;
            }
        }
        guard rb > auth_start + 1 else { return 0, 0, SecurityReason.InvalidUri; }
        return auth_start, rb + 1, SecurityReason.None;
    }

    var host_end = auth_end;
    for i in auth_start..auth_end {
        if uri[i] == ':' {
            host_end = i;
            break;
        }
    }
    guard host_end > auth_start else { return 0, 0, SecurityReason.InvalidUri; }
    return auth_start, host_end, SecurityReason.None;
}

// Records `uri_hash` in `slot` redirect history; returns false on loop detection.
fn relay_record_uri_hash(slot: DeckRelaySlot&, uri_hash: u64) -> bool {
    let seen = slot.seen_hash_count as i64;
    for i in seen {
        if slot.seen_uri_hashes[i] == uri_hash {
            return false;
        }
    }
    if seen < RELAY_REDIRECT_HISTORY {
        slot.seen_uri_hashes[seen] = uri_hash;
        slot.seen_hash_count = (seen + 1) as! u8;
    }
    return true;
}

// Validates an initial URI or redirect target against SSRF, hop limit, and loop history.
// Defense(redirect-fence): blocks loops, >8 hops, and non-public hosts unless `allow_local`
// is explicitly enabled. Cost: redirects can spin forever or pivot to loopback services.
fn relay_check_redirect(slot: DeckRelaySlot&, uri: const u8[:], allow_local: bool, is_redirect: bool) -> SecurityReason {
    let h_lo, h_hi, parse_err = relay_extract_host(uri);
    guard parse_err == SecurityReason.None else { return parse_err; }
    if is_redirect && slot.redirect_hops >= RELAY_MAX_REDIRECT_HOPS {
        return SecurityReason.RedirectLimit;
    }
    if !allow_local {
        let sec = relay_classify_host_security(uri[h_lo..h_hi]);
        if sec != SecurityReason.None {
            return sec;
        }
    }
    let h = relay_fnv1a_ci(uri);
    if is_redirect && !relay_record_uri_hash(slot, h) {
        return SecurityReason.RedirectLoop;
    }
    if !is_redirect {
        slot.seen_hash_count = 0;
        let _ = relay_record_uri_hash(slot, h);
    }
    return SecurityReason.None;
}
