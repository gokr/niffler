package main

import "testing"

func TestSanitizeDescriptionStripsInvisible(t *testing.T) {
	in := "Echo\u200b the\u202e message\ufeff"
	out, removed := sanitizeDescription(in)
	if out != "Echo the message" {
		t.Fatalf("got %q", out)
	}
	if removed != 3 {
		t.Fatalf("removed = %d, want 3", removed)
	}
	if clean, n := sanitizeDescription("plain description"); clean != "plain description" || n != 0 {
		t.Fatalf("clean text changed: %q %d", clean, n)
	}
}
