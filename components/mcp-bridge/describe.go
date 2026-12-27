package main

// Invisible-character hygiene for advertised tool/prompt descriptions.
//
// A separate module from components/mcp (the two components stay independent
// Go modules), so this is the minimal copy of the scrub that side uses:
// mcp_add already reported the finding (with line numbers) as an advisory
// warning when the contract was probed; the bridge's job is only to make sure
// what the CATALOG advertises is what a human sees. Zero-width and bidi
// characters are invisible in a rendered description but are tokens to the
// model — and unlike skill prose (delivered once as a tool result), a tool
// description is re-sent on every request. The stored record keeps the
// original so the warning stays true.

import (
	"strings"
	"unicode/utf8"
)

func invisibleChar(r rune) bool {
	switch {
	case r <= 0x08, r == 0x0B, r == 0x0C, r >= 0x0E && r <= 0x1F, r == 0x7F:
		return true
	case r >= 0x200B && r <= 0x200D, r == 0x2060, r == 0xFEFF:
		return true
	case r >= 0x202A && r <= 0x202E, r >= 0x2066 && r <= 0x2069:
		return true
	case r >= 0xE0000 && r <= 0xE007F:
		return true
	case r >= 0xFE00 && r <= 0xFE0F, r >= 0xE0100 && r <= 0xE01EF:
		return true
	}
	return false
}

// sanitizeDescription strips invisible characters from s and reports how many
// were removed. A clean description returns unchanged with 0.
func sanitizeDescription(s string) (string, int) {
	if utf8.ValidString(s) && !strings.ContainsFunc(s, invisibleChar) {
		return s, 0
	}
	var b strings.Builder
	removed := 0
	for _, r := range strings.ToValidUTF8(s, "") {
		if invisibleChar(r) {
			removed++
			continue
		}
		b.WriteRune(r)
	}
	return b.String(), removed
}
