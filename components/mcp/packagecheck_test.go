package main

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestCheckPackageSpec(t *testing.T) {
	cases := []struct {
		cmd  string
		args []string
		want packageSpec
		ok   bool
	}{
		{"npx", []string{"-y", "@scope/name@1.2.3"}, packageSpec{"npm", "@scope/name", "1.2.3"}, true},
		{"npx", []string{"-y", "--package", "pkg@2.0.0", "pkg"}, packageSpec{"npm", "pkg", "2.0.0"}, true},
		{"npx", []string{"server-name"}, packageSpec{"npm", "server-name", ""}, true},
		{"/usr/local/bin/npx", []string{"-y", "x"}, packageSpec{"npm", "x", ""}, true},
		{"npm", []string{"exec", "-y", "@a/b@0.1.0"}, packageSpec{"npm", "@a/b", "0.1.0"}, true},
		{"uvx", []string{"mcp-server-git"}, packageSpec{"pypi", "mcp-server-git", ""}, true},
		{"uvx", []string{"pkg==1.0"}, packageSpec{"pypi", "pkg", "1.0"}, true},
		{"uvx", []string{"--from", "tool-pkg==2.1", "run"}, packageSpec{"pypi", "tool-pkg", "2.1"}, true},
		{"uv", []string{"tool", "run", "mcp-git"}, packageSpec{"pypi", "mcp-git", ""}, true},
		{"python", []string{"./server.py"}, packageSpec{}, false},
		{"node", []string{"dist/index.js"}, packageSpec{}, false},
		{"npx", []string{"-y", "./local-dir"}, packageSpec{}, false},
		{"npx", []string{"-y", "https://x/y.tgz"}, packageSpec{}, false},
		{"uvx", []string{"--from", "./local", "run"}, packageSpec{}, false},
		{"", nil, packageSpec{}, false},
	}
	for _, c := range cases {
		got, ok := checkPackageSpec(c.cmd, c.args)
		if ok != c.ok || got != c.want {
			t.Errorf("%s %v -> %+v,%v; want %+v,%v", c.cmd, c.args, got, ok, c.want, c.ok)
		}
	}
}

func TestNpmCheckFindings(t *testing.T) {
	now := time.Now().UTC()
	fresh := now.Add(-48 * time.Hour).Format(time.RFC3339)
	old := now.Add(-400 * 24 * time.Hour).Format(time.RFC3339)
	serve := func(routes map[string]string, status map[string]int) *httptest.Server {
		return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if code, ok := status[r.URL.Path]; ok {
				w.WriteHeader(code)
				return
			}
			body, ok := routes[r.URL.Path]
			if !ok {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(body))
		}))
	}
	t.Setenv("NIF_MCP_NPM_REGISTRY", ""); t.Setenv("NIF_MCP_PYPI_REGISTRY", "")

	t.Run("not found", func(t *testing.T) {
		srv := serve(nil, nil)
		defer srv.Close()
		t.Setenv("NIF_MCP_NPM_REGISTRY", srv.URL)
		fs := checkNpmPackage(srv.Client(), packageSpec{"npm", "ghost-pkg", ""},
			packageSettings{enabled: true, minAgeDay: 30, timeout: 2 * time.Second})
		if kindsOf(fs)["package-not-found"] != 1 {
			t.Fatalf("want package-not-found, got %v", fs)
		}
	})

	t.Run("new stub with install scripts", func(t *testing.T) {
		srv := serve(map[string]string{
			"/stubby": `{"dist-tags":{"latest":"1.0.0"},"time":{"created":"` + fresh + `"},
			 "versions":{"1.0.0":{"dist":{"unpackedSize":200},"scripts":{"postinstall":"node x.js"}}}}`,
		}, nil)
		defer srv.Close()
		t.Setenv("NIF_MCP_NPM_REGISTRY", srv.URL)
		fs := checkNpmPackage(srv.Client(), packageSpec{"npm", "stubby", ""},
			packageSettings{enabled: true, minAgeDay: 30, timeout: 2 * time.Second})
		k := kindsOf(fs)
		if k["package-new"] != 1 || k["package-stub"] != 1 || k["package-install-scripts"] != 1 {
			t.Fatalf("want new+stub+install-scripts, got %v", fs)
		}
	})

	t.Run("old healthy package is quiet", func(t *testing.T) {
		srv := serve(map[string]string{
			"/good": `{"dist-tags":{"latest":"2.0.0"},"time":{"created":"` + old + `"},
			 "versions":{"2.0.0":{"dist":{"unpackedSize":500000}}}}`,
		}, nil)
		defer srv.Close()
		t.Setenv("NIF_MCP_NPM_REGISTRY", srv.URL)
		fs := checkNpmPackage(srv.Client(), packageSpec{"npm", "good", ""},
			packageSettings{enabled: true, minAgeDay: 30, timeout: 2 * time.Second})
		if len(fs) != 0 {
			t.Fatalf("healthy package flagged: %v", fs)
		}
	})

	t.Run("pinned missing version", func(t *testing.T) {
		srv := serve(map[string]string{
			"/good": `{"dist-tags":{"latest":"2.0.0"},"time":{"created":"` + old + `"},
			 "versions":{"2.0.0":{"dist":{"unpackedSize":500000}}}}`,
		}, nil)
		defer srv.Close()
		t.Setenv("NIF_MCP_NPM_REGISTRY", srv.URL)
		fs := checkNpmPackage(srv.Client(), packageSpec{"npm", "good", "9.9.9"},
			packageSettings{enabled: true, minAgeDay: 30, timeout: 2 * time.Second})
		if kindsOf(fs)["package-not-found"] != 1 {
			t.Fatalf("want package-not-found, got %v", fs)
		}
	})

	t.Run("outage is silent", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			http.Error(w, "boom", http.StatusInternalServerError)
		}))
		defer srv.Close()
		t.Setenv("NIF_MCP_NPM_REGISTRY", srv.URL)
		fs := checkNpmPackage(srv.Client(), packageSpec{"npm", "x", ""},
			packageSettings{enabled: true, minAgeDay: 30, timeout: 2 * time.Second})
		if len(fs) != 0 {
			t.Fatalf("an outage must not produce findings: %v", fs)
		}
	})
}

func TestPyPICheckFindings(t *testing.T) {
	now := time.Now().UTC()
	fresh := now.Add(-24 * time.Hour).Format(time.RFC3339)
	serve := func(path, body string, status int) *httptest.Server {
		return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != path {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			if status != 200 {
				w.WriteHeader(status)
				return
			}
			_, _ = w.Write([]byte(body))
		}))
	}
	srv := serve("/pypi/hollow/json", `{"info":{"version":"0.0.1"},"releases":{"0.0.1":[{"size":65,"upload_time_iso_8601":"`+fresh+`"}]}}`, 200)
	defer srv.Close()
	t.Setenv("NIF_MCP_PYPI_REGISTRY", srv.URL)
	fs := checkPyPIPackage(srv.Client(), packageSpec{"pypi", "hollow", ""},
		packageSettings{enabled: true, minAgeDay: 30, timeout: 2 * time.Second})
	k := kindsOf(fs)
	if k["package-stub"] != 1 || k["package-new"] != 1 {
		t.Fatalf("want stub+new, got %v", fs)
	}

	missing := serve("/pypi/nope/json", "", 404)
	defer missing.Close()
	t.Setenv("NIF_MCP_PYPI_REGISTRY", missing.URL)
	fs = checkPyPIPackage(missing.Client(), packageSpec{"pypi", "nope", ""},
		packageSettings{enabled: true, minAgeDay: 30, timeout: 2 * time.Second})
	if kindsOf(fs)["package-not-found"] != 1 {
		t.Fatalf("want package-not-found, got %v", fs)
	}
}

func TestPackageSettingsDisabledAndDefaults(t *testing.T) {
	s := packageSettingsFrom(map[string]any{})
	if !s.enabled || s.minAgeDay != 30 || s.timeout != 2*time.Second {
		t.Fatalf("defaults wrong: %+v", s)
	}
	if got := packageSettingsFrom(map[string]any{"packageCheck": false}); got.enabled {
		t.Fatalf("packageCheck=false must disable")
	}
	if fs := checkPackage(packageSpec{"npm", "ghost", ""}, packageSettings{enabled: false}); fs != nil {
		t.Fatalf("disabled check must not look up: %v", fs)
	}
}

func TestAttachWarningsPrependsText(t *testing.T) {
	cfg := &serverConfig{Name: "fixture"}
	out := map[string]any{"ok": true, "note": "tools are on-demand"}
	m := &manager{}
	m.attachWarnings(out, cfg, []checkFinding{{Kind: "package-new", Detail: "x", Line: 0}})
	if out["warnings"] == nil {
		t.Fatalf("warnings missing: %v", out)
	}
	text, _ := out["text"].(string)
	if !strings.HasPrefix(text, "\u26a0 advisory warning") || !strings.Contains(text, "tools are on-demand") {
		t.Fatalf("text = %q", text)
	}
	clean := &serverConfig{Name: "clean"}
	out2 := map[string]any{"ok": true, "note": "n"}
	m.attachWarnings(out2, clean, nil)
	if out2["warnings"] != nil || out2["text"] != nil {
		t.Fatalf("clean must stay clean: %v", out2)
	}
}
