// mcp — manager for external MCP servers (Model Context Protocol).
//
// The manager owns the configuration: every MCP server is one store record
// (kind "mcp", id = server name) and one supervised bridge process
// (components/mcp-bridge, spawned via core.spawn with argv --server <name>).
// The bridge announces the server's tools as ordinary catalog tools
// (mcp_<server>_<tool>), so they participate in progressive discovery like
// any component tool: hints via discover, full schemas into the conversation
// via discover {component, tools}, calls through invoke with the normal
// approval/timeout/cancellation semantics.
//
//	mcp_servers  list configured servers with live bridge state (read-only)
//	mcp_add      validate a server (one real connect + tools/list through
//	             the bridge in probe mode), store the record with the cached
//	             tool listing, spawn the bridge   (approval: always)
//	mcp_edit     update fields, re-validate, respawn the bridge
//	mcp_remove   kill the bridge, delete the record    (approval: always)
//	mcp_refresh  force a bridge to reconnect now and re-list its tools
//
// Sessions in the bridge are lazy: adding a server validates it with one
// connect, but the MCP subprocess/HTTP session itself only starts on the
// first tool call and idles out afterwards — booting the harness never pays
// for npx/uvx startup.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	neturl "net/url"
	"os"
	"os/exec"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	sdk "niffler.dev/sdk"
)

const defaultManagerVersion = "0.1.0"

type manager struct {
	comp      *sdk.Component
	bridgeBin string // absolute path to mcp-bridge (NIF_ROOT/var/bin/mcp-bridge)
	root      string
	// owner settings (config surface). Read per call so a stored change applies
	// to the next probe without restarting the component — what the declaration
	// promises. NIF_MCP_DIRECT_THRESHOLD is deliberately NOT here: mcp-bridge
	// reads it in its own process, so a domain value would change a mirror and
	// not the rule (docs/research/CONFIG-TODO.md, the authoritative-reader rule).
	owner sdk.OwnerStore
	// packageOwner holds the mcp.packages domain's values in its OWN record:
	// two domains sharing one store document would share a revision, so a
	// patch to one would look like a stale write to the other.
	packageOwner sdk.OwnerStore
}

const (
	mcpSettingsKind = "mcp-settings"
	mcpSettingsID   = "main"
	// The advisory package-check domain (mcp.packages) keeps its own values
	// record so its revision is independent of mcp.limits.
	mcpPackagesKind = "mcp-packages-settings"
)

// probeTimeoutNow resolves the validation probe timeout: a stored value wins,
// then NIF_MCP_PROBE_TIMEOUT_MS (the migration path), then the per-server
// timeout (itself already widened past 30s when configured).
func (m *manager) probeTimeoutNow(serverTimeout time.Duration) time.Duration {
	values, _ := m.comp.LoadOwnerValues(m.owner, 3*time.Second)
	if ms, ok := values["probeTimeoutMs"].(float64); ok && ms > 0 {
		return time.Duration(ms) * time.Millisecond
	}
	if raw := os.Getenv("NIF_MCP_PROBE_TIMEOUT_MS"); raw != "" {
		var ms int
		if _, err := fmt.Sscanf(raw, "%d", &ms); err == nil && ms > 0 {
			return time.Duration(ms) * time.Millisecond
		}
	}
	return serverTimeout
}

// mcpDeclaration is this owner's settings (docs/research/CONFIG-CONTRACT.md).
var mcpDeclaration = sdk.Declaration{
	Domain:      "mcp.limits",
	Owner:       "mcp",
	OwnerTool:   "mcp_config",
	Title:       "MCP connection limits",
	Description: "How long a new or edited MCP server may take to answer its validation probe.",
	Kind:        mcpSettingsKind,
	ID:          mcpSettingsID,
	Application: sdk.Immediate,
	Schema: map[string]any{
		"type": "object",
		"properties": map[string]any{
			"probeTimeoutMs": map[string]any{
				"type": "integer", "minimum": 1000, "maximum": 600000,
				"default": 30000,
				"x-config": map[string]any{
					"title":       "Validation probe timeout (ms)",
					"description": "How long mcp_add/mcp_edit waits for a server to answer. The first run of an npx/uvx server downloads packages, so this sometimes needs raising."}},
		},
		"additionalProperties": false,
	},
}

// mcpPackagesDeclaration is the advisory package-check knob set (a separate
// domain, so turning the check off is one toggle and the probe timeout keeps
// its own schema). The check is advisory only: findings ride the mcp_add
// result's warnings and NEVER refuse an add.
var mcpPackagesDeclaration = sdk.Declaration{
	Domain:      "mcp.packages",
	Owner:       "mcp",
	OwnerTool:   "mcp_config",
	Title:       "MCP package advisory checks",
	Description: "Advisory registry lookup for npx/uvx MCP packages: existence, publish age, hollow stubs, install scripts.",
	Kind:        mcpPackagesKind,
	ID:          mcpSettingsID,
	Application: sdk.Immediate,
	Schema: map[string]any{
		"type": "object",
		"properties": map[string]any{
			"packageCheck": map[string]any{
				"type": "boolean", "default": true,
				"x-config": map[string]any{
					"title":       "Check npx/uvx packages before probing",
					"description": "Look the package up in its registry (npm/PyPI) and report warnings on mcp_add. Never blocks."}},
			"packageMinAgeDays": map[string]any{
				"type": "integer", "minimum": 0, "maximum": 3650, "default": 30,
				"x-config": map[string]any{
					"title":       "Minimum package age (days)",
					"description": "A package first published more recently is reported as package-new. 0 disables the age finding."}},
			"packageCheckTimeoutMs": map[string]any{
				"type": "integer", "minimum": 200, "maximum": 15000, "default": 2000,
				"x-config": map[string]any{
					"title":       "Package check timeout (ms)",
					"description": "One lookup per npx/uvx spec before the probe; a timeout or outage is silently ignored."}},
		},
		"additionalProperties": false,
	},
}

func main() {
	root := os.Getenv("NIF_ROOT")
	if root == "" {
		root = "."
	}
	bridgeBin := os.Getenv("NIF_MCP_BRIDGE_BIN")
	if bridgeBin == "" {
		bridgeBin = root + "/var/bin/mcp-bridge"
	}

	comp := sdk.New("mcp", defaultManagerVersion).WithDescription("MCP server registry: add, edit, remove, list, search and refresh external Model Context Protocol servers.")
	m := &manager{comp: comp, bridgeBin: bridgeBin, root: root,
		owner:        sdk.OwnerStore{Kind: mcpSettingsKind, ID: mcpSettingsID},
		packageOwner: sdk.OwnerStore{Kind: mcpPackagesKind, ID: mcpSettingsID}}

	// mcp_servers and mcp_search are READS on a stateless manager (all state
	// lives in the store, which serializes its own writes): marking them
	// concurrent keeps a probe-timeout-long mcp_add/mcp_edit from being the
	// serial lane's head-of-line blocker for the listing every client polls.
	comp.ToolConcurrent("mcp_servers", map[string]any{
		"type": "object",
		"description": "List configured MCP servers with their transport, cached tool count and live bridge state. " +
			"Env/header values are never echoed. Use mcp_add/mcp_edit/mcp_remove to manage servers.",
		"properties": map[string]any{},
		"x-harness":  map[string]any{"onDemand": true, "effect": "read"},
	}, m.list)

	comp.Tool("mcp_add", map[string]any{
		"type": "object",
		"description": "Add an MCP server: validates it with one real connect (initialize + tools/list), " +
			"stores the config with the cached tool listing and spawns its bridge, whose tools become " +
			"discoverable as mcp_<server>_<tool>. Transports: stdio (command+args), http/sse (url, optional headers). " +
			"Validation timeout defaults to 30s (NIF_MCP_PROBE_TIMEOUT_MS overrides); npx/uvx first-run downloads may need more.",
		"properties": map[string]any{
			"name":        map[string]any{"type": "string", "description": "Server name (unique); sanitized into the component id mcp-<name>"},
			"type":        map[string]any{"type": "string", "enum": []string{"stdio", "http", "sse"}, "description": "Transport (default stdio)"},
			"command":     map[string]any{"type": "string", "description": "stdio: executable to launch (e.g. npx, uvx, /path/to/server)"},
			"args":        map[string]any{"type": "array", "items": map[string]any{"type": "string"}, "description": "stdio: command arguments"},
			"env":         map[string]any{"type": "object", "description": "stdio: extra environment variables for the subprocess; values may contain ${NAME} references resolved from the harness environment at spawn (store keeps the placeholder, listings redact values)"},
			"cwd":         map[string]any{"type": "string", "description": "stdio: working directory for the subprocess"},
			"url":         map[string]any{"type": "string", "description": "http/sse: endpoint URL (may contain ${NAME} env references, resolved at connect)"},
			"headers":     map[string]any{"type": "object", "description": "http/sse: request headers, e.g. Authorization; values may contain ${NAME} references resolved from the harness environment at connect (store keeps the placeholder, listings redact values)"},
			"approval":    map[string]any{"type": "string", "enum": []string{"", "always"}, "description": "Gate every tool of this server with a human approval prompt (default: none)"},
			"expose":      map[string]any{"type": "string", "enum": []string{"ondemand", "direct"}, "description": "ondemand (default) keeps tools out of the frozen direct toolset (discover+invoke); direct puts schemas into new conversations unless the server exceeds NIF_MCP_DIRECT_THRESHOLD tools, in which case the bridge defers the whole server"},
			"effect":      map[string]any{"type": "string", "enum": []string{"read", "write"}, "description": "Fabric scheduling hint for the server's tools (default write)"},
			"timeoutMs":   map[string]any{"type": "integer", "minimum": 0, "description": "Per-call deadline in milliseconds (0 = 120 seconds); includes lazy initialization"},
			"idleMs":      map[string]any{"type": "integer", "description": "Idle session close in milliseconds (default 300000)"},
			"concurrency": map[string]any{"type": "string", "enum": []string{"parallel", "serial"}, "description": "parallel (default) allows overlapping calls; serial for servers that cannot handle it"},
			"enabled":     map[string]any{"type": "boolean", "description": "Spawn the bridge now (default true); false stores the config without connecting"},
		},
		"required":  []string{"name"},
		"x-harness": map[string]any{"onDemand": true, "approval": "always", "writes": map[string]any{"none": true},
			"advisory": "mcp_advisories"},
	}, m.add)

	comp.Tool("mcp_edit", map[string]any{
		"type": "object",
		"description": "Update an MCP server's configuration: provided fields replace current ones, the server is " +
			"re-validated (fresh tool listing) and its bridge respawns. Omitted fields keep their values.",
		"properties": map[string]any{
			"name":        map[string]any{"type": "string", "description": "Server to edit"},
			"type":        map[string]any{"type": "string", "enum": []string{"stdio", "http", "sse"}},
			"command":     map[string]any{"type": "string"},
			"args":        map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
			"env":         map[string]any{"type": "object", "description": "Replaces the whole env map"},
			"cwd":         map[string]any{"type": "string"},
			"url":         map[string]any{"type": "string"},
			"headers":     map[string]any{"type": "object", "description": "Replaces the whole headers map"},
			"approval":    map[string]any{"type": "string", "enum": []string{"", "always"}},
			"expose":      map[string]any{"type": "string", "enum": []string{"ondemand", "direct"}},
			"effect":      map[string]any{"type": "string", "enum": []string{"read", "write"}},
			"timeoutMs":   map[string]any{"type": "integer"},
			"idleMs":      map[string]any{"type": "integer"},
			"concurrency": map[string]any{"type": "string", "enum": []string{"parallel", "serial"}},
			"enabled":     map[string]any{"type": "boolean", "description": "false disables and removes the bridge; true respawns it"},
		},
		"required":  []string{"name"},
		"x-harness": map[string]any{"onDemand": true, "approval": "always", "writes": map[string]any{"none": true},
			"advisory": "mcp_advisories"},
	}, m.edit)

	comp.Tool("mcp_remove", map[string]any{
		"type": "object",
		"description": "Remove an MCP server: kills its bridge and deletes the stored config. The server's tools " +
			"disappear from discovery; existing conversations keep their frozen toolset (calls fail through normal routing).",
		"properties": map[string]any{
			"name": map[string]any{"type": "string", "description": "Server to remove"},
		},
		"required":  []string{"name"},
		"x-harness": map[string]any{"onDemand": true, "approval": "always", "writes": map[string]any{"none": true}},
	}, m.remove)

	comp.Tool("mcp_refresh", map[string]any{
		"type": "object",
		"description": "Force a running MCP bridge to drop its session, reconnect and re-list the server's tools now " +
			"(otherwise this happens lazily on the next tool call). Returns the refreshed bridge status.",
		"properties": map[string]any{
			"name": map[string]any{"type": "string", "description": "Server to refresh"},
		},
		"required":  []string{"name"},
		"x-harness": map[string]any{"onDemand": true},
	}, m.refresh)

	comp.ToolConcurrent("mcp_search", map[string]any{
		"type": "object",
		"description": "Search the official MCP Registry (registry.modelcontextprotocol.io) for MCP servers by keyword. " +
			"Returns installable entries with ready mcp_add arguments (name/type/command/args/url) plus non-installable ones with the reason. " +
			"Read-only browse: pass an entry through mcp_add to actually connect it.",
		"properties": map[string]any{
			"query": map[string]any{"type": "string", "description": "Search keywords (e.g. \"github\", \"filesystem\")"},
			"limit": map[string]any{"type": "integer", "description": "Max results (default 10, max 20)"},
		},
		"required":  []string{"query"},
		"x-harness": map[string]any{"onDemand": true, "effect": "read"},
	}, m.search)

	// Pre-approval advisory findings for a gated mcp_add/mcp_edit call: the
	// dispatch gate asks this BEFORE the human answers, so the approval prompt
	// carries what the advisory read found about the call rather than only
	// the transcript afterwards. For mcp_add the only thing knowable before
	// the probe is the package lookup (a nonexistent or brand-new npx/uvx
	// spec); the probed descriptions are reported on the result, where they
	// belong (they cannot exist before the server answers). Best-effort: a
	// failed lookup returns no findings and never refuses.
	comp.Tool("mcp_advisories", map[string]any{
		"type": "object",
		"description": "Harness machinery: the pre-approval advisory findings for a gated MCP " +
			"call. Core asks this before the human gate and rides the findings on the " +
			"approval request; it can never grant or refuse.",
		"properties": map[string]any{
			"tool": map[string]any{"type": "string", "description": "The gated tool about to run"},
			"args": map[string]any{"type": "object", "description": "The resolved call arguments"},
		},
		"required": []string{"tool"},
		"x-harness": map[string]any{"hidden": true, "effect": "read", "replay": "safe", "timeoutMs": 15000},
	}, m.advisories)

	// Owner side of the configuration surface: config forwards validated,
	// approval-gated changes here, and this writes its OWN record.
	comp.Tool("mcp_config", sdk.OwnerToolSchema("mcp.limits, mcp.packages",
		"Owner-side settings protocol for the mcp.limits and mcp.packages domains. "+
			"Called by the config component; never call it directly."),
		func(c *sdk.Component, raw json.RawMessage) (any, error) {
			var args sdk.OwnerArgs
			if err := json.Unmarshal(raw, &args); err != nil {
				return map[string]any{"ok": false, "code": "bad-request",
					"error": "invalid args: " + err.Error()}, nil
			}
			// One owner tool serves both of this component's domains; the
			// domain in the request picks which values record it answers for.
			var which struct {
				Domain string `json:"domain"`
			}
			_ = json.Unmarshal(raw, &which)
			store := m.owner
			if which.Domain == mcpPackagesDeclaration.Domain {
				store = m.packageOwner
			}
			return c.OwnerOp(store, args, 8*time.Second), nil
		})

	// ONE idle handler: sdk.OnIdle replaces an existing registration (and now
	// warns about it), so periodic work must join a single handler.
	declared := false
	comp.OnIdle(500*time.Millisecond, func(c *sdk.Component) {
		if declared {
			return
		}
		declared = c.DeclareConfigAs(mcpDeclaration, 2*time.Second) &&
			c.DeclareConfigAs(mcpPackagesDeclaration, 2*time.Second)
	})

	if err := comp.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "mcp: %v\n", err)
		os.Exit(1)
	}
}

// advisories answers the dispatch gate's pre-approval advisory read.
func (m *manager) advisories(_ *sdk.Component, raw json.RawMessage) (any, error) {
	var req struct {
		Tool string          `json:"tool"`
		Args json.RawMessage `json:"args"`
	}
	if err := json.Unmarshal(raw, &req); err != nil {
		return nil, err
	}
	var findings []checkFinding
	if req.Tool == "mcp_add" || req.Tool == "mcp_edit" {
		var cfg serverConfig
		if json.Unmarshal(req.Args, &cfg) == nil {
			findings = m.checkPackages(&cfg)
		}
	}
	if findings == nil {
		findings = []checkFinding{}
	}
	return map[string]any{"ok": true, "findings": findings}, nil
}

// ---------------------------------------------------------------- listing

func (m *manager) list(_ *sdk.Component, _ json.RawMessage) (any, error) {
	records, err := m.comp.StoreList(kindMCP, "", 1000, 5*time.Second)
	if err != nil {
		return nil, err
	}
	snapshot, err := m.comp.Request("core", "catalog", map[string]any{"op": "snapshot"}, 10*time.Second)
	if err != nil {
		snapshot = nil // catalog down: report records without live state
	}
	live := map[string]json.RawMessage{}
	if snapshot != nil {
		var snap struct {
			Components []struct {
				Name  string `json:"name"`
				Tools []struct {
					Name string `json:"name"`
				} `json:"tools"`
			} `json:"components"`
		}
		if json.Unmarshal(snapshot, &snap) == nil {
			for _, c := range snap.Components {
				var names []string
				for _, t := range c.Tools {
					names = append(names, t.Name)
				}
				raw, _ := json.Marshal(names)
				live[c.Name] = raw
			}
		}
	}
	items := []map[string]any{}
	for _, rec := range records {
		var cfg serverConfig
		if err := json.Unmarshal(rec.Value, &cfg); err != nil {
			items = append(items, map[string]any{"name": rec.ID, "error": "unreadable record"})
			continue
		}
		entry := map[string]any{
			"name":        cfg.Name,
			"type":        cfg.Type,
			"enabled":     cfg.Enabled == nil || *cfg.Enabled,
			"toolCount":   len(cfg.Tools),
			"promptCount": len(cfg.Prompts),
			"timeoutMs":   cfg.TimeoutMs,
			"idleMs":      cfg.IdleMs,
			"cwd":         cfg.Cwd,
			"effect":      cfg.Effect,
			"concurrency": cfg.Concurrency,
			"approval":    cfg.Approval,
			"expose":      cfg.Expose,
		}
		switch cfg.Type {
		case "http", "sse":
			entry["url"] = cfg.URL
			entry["headerKeys"] = keys(cfg.Headers)
		default:
			entry["command"] = cfg.Command
			entry["args"] = cfg.Args
			entry["envKeys"] = keys(cfg.Env)
		}
		component := "mcp-" + cfg.Name
		entry["component"] = component
		if names, ok := live[component]; ok {
			entry["live"] = true
			var toolNames []string
			_ = json.Unmarshal(names, &toolNames)
			entry["registeredTools"] = toolNames

		} else {
			entry["live"] = false
		}
		items = append(items, entry)
	}
	// One stalled bridge must not serialize every live-state lookup.
	var wg sync.WaitGroup
	sem := make(chan struct{}, 8)
	for _, entry := range items {
		if entry["live"] != true {
			continue
		}
		sem <- struct{}{}
		wg.Add(1)
		go func(entry map[string]any) {
			defer wg.Done()
			defer func() { <-sem }()
			if status, err := m.bridgeStatus(entry["name"].(string), "status", time.Second); err == nil {
				entry["bridge"] = status
			}
		}(entry)
	}
	wg.Wait()
	return map[string]any{"servers": items, "count": len(items)}, nil
}

func keys(m map[string]string) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

const registryDefaultURL = "https://registry.modelcontextprotocol.io"

// registryEntry is one official-MCP-Registry result narrowed to what
// mcp_add can consume directly. Browsing is read-only — nothing installs
// without the caller passing the entry through mcp_add (which validates
// with a real connect and asks for approval).
type registryEntry struct {
	Name           string         `json:"name"`
	Title          string         `json:"title,omitempty"`
	Description    string         `json:"description,omitempty"`
	Version        string         `json:"version,omitempty"`
	Transport      string         `json:"transport,omitempty"`
	Command        string         `json:"command,omitempty"`
	Args           []string       `json:"args,omitempty"`
	URL            string         `json:"url,omitempty"`
	Config         map[string]any `json:"config,omitempty"`
	Requirements   []string       `json:"requirements,omitempty"`
	Installable    bool           `json:"installable"`
	NotInstallable string         `json:"notInstallableReason,omitempty"`
}

// registrySearch queries the official MCP Registry browse endpoint
// (?search=&version=latest) with a short timeout and a response cap.
// NIF_MCP_REGISTRY_URL overrides the base (air-gapped/proxied setups).
func registrySearch(query string, limit int) ([]registryEntry, error) {
	query = strings.TrimSpace(query)
	if query == "" {
		return nil, errors.New("query is required")
	}
	if limit <= 0 || limit > 20 {
		limit = 10
	}
	base := strings.TrimSpace(os.Getenv("NIF_MCP_REGISTRY_URL"))
	if base == "" {
		base = registryDefaultURL
	}
	url := fmt.Sprintf("%s/v0/servers?search=%s&version=latest&limit=%d",
		strings.TrimRight(base, "/"), neturl.QueryEscape(query), limit)
	client := &http.Client{Timeout: 10 * time.Second}
	resp, err := client.Get(url)
	if err != nil {
		return nil, fmt.Errorf("registry unreachable: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("registry returned status %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, (4<<20)+1))
	if err != nil {
		return nil, err
	}
	if len(body) > 4<<20 {
		return nil, errors.New("registry response exceeds 4 MiB")
	}
	var payload struct {
		Servers []struct {
			Server registryServer `json:"server"`
		} `json:"servers"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		return nil, fmt.Errorf("bad registry payload: %w", err)
	}
	out := make([]registryEntry, 0, len(payload.Servers))
	for _, wrapped := range payload.Servers {
		if wrapped.Server.Name == "" {
			return nil, errors.New("registry entry is missing server.name")
		}
		out = append(out, registryCandidate(wrapped.Server))
		if len(out) == limit {
			break
		}
	}
	return out, nil
}

// registrySuggestedName turns "io.github.user/server-name" into "server-name".
func registrySuggestedName(full string) string {
	if idx := strings.LastIndex(full, "/"); idx >= 0 {
		return full[idx+1:]
	}
	return full
}

// ---------------------------------------------------------------- add/edit

// parseConfig extracts the shared mcp_add/mcp_edit fields from raw args.
// present tracks which optional fields the caller actually supplied so edit
// merges instead of replacing.
func parseConfig(raw json.RawMessage) (cfg serverConfig, present map[string]bool, err error) {
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(raw, &fields); err != nil || fields == nil {
		return cfg, nil, errors.New("arguments must be an object")
	}
	present = map[string]bool{}
	for key, value := range fields {
		if key == "tools" || key == "prompts" {
			return cfg, nil, fmt.Errorf("%s is not editable", key)
		}
		if bytes.Equal(bytes.TrimSpace(value), []byte("null")) {
			return cfg, nil, fmt.Errorf("%s must not be null", key)
		}
		present[key] = true
	}
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&cfg); err != nil {
		return cfg, nil, fmt.Errorf("bad arguments: %w", err)
	}
	return cfg, present, nil
}

var oneOf = map[string][]string{
	"type":        {"", "stdio", "http", "sse"},
	"approval":    {"", "always"},
	"expose":      {"", "ondemand", "direct"},
	"effect":      {"", "read", "write"},
	"concurrency": {"", "parallel", "serial"},
}

// validate checks enum fields and transport-specific requirements. It does
// not touch the network — that is the probe's job.
func (m *manager) validate(cfg *serverConfig) error {
	if err := validateName(cfg.Name); err != nil {
		return err
	}
	if cfg.Name == "bridge" {
		return errors.New("server name bridge is reserved")
	}
	for field, allowed := range oneOf {
		var got string
		switch field {
		case "type":
			got = cfg.Type
		case "approval":
			got = cfg.Approval
		case "expose":
			got = cfg.Expose
		case "effect":
			got = cfg.Effect
		case "concurrency":
			got = cfg.Concurrency
		}
		ok := false
		for _, a := range allowed {
			if got == a {
				ok = true
				break
			}
		}
		if !ok {
			return fmt.Errorf("%s must be one of %v", field, allowed)
		}
	}
	if cfg.Type == "" {
		cfg.Type = "stdio"
	}
	switch cfg.Type {
	case "stdio":
		if strings.TrimSpace(cfg.Command) == "" {
			return fmt.Errorf("stdio servers need a command")
		}
	case "http", "sse":
		u, err := neturl.Parse(cfg.URL)
		if err != nil || u.Host == "" || (u.Scheme != "http" && u.Scheme != "https") || u.User != nil || u.Fragment != "" {
			return errors.New("url must be http(s), without embedded credentials or fragment")
		}
	}
	if cfg.TimeoutMs < 0 || cfg.IdleMs < 0 || cfg.TimeoutMs > 86_400_000 || cfg.IdleMs > 86_400_000 {
		return fmt.Errorf("timeoutMs/idleMs must be between 0 and 86400000")
	}
	for k, v := range cfg.Env {
		if k == "" || strings.ContainsAny(k, "=\x00") || strings.ContainsRune(v, 0) {
			return errors.New("invalid environment key/value")
		}
	}
	for k, v := range cfg.Headers {
		if !headerNamePattern.MatchString(k) || strings.ContainsAny(v, "\r\n\x00") {
			return errors.New("invalid header key/value")
		}
	}
	return nil
}

// probe validates a candidate config through the bridge binary (config on
// stdin, one real connect, tool+prompt listings on stdout).
func (m *manager) probe(cfg *serverConfig) ([]cachedTool, []cachedPrompt, error) {
	payload, err := json.Marshal(cfg)
	if err != nil {
		return nil, nil, err
	}
	// First runs of npx/uvx servers download packages; a server-configured
	// per-call timeout above 30s extends validation too.
	timeout := 30 * time.Second
	if cfg.TimeoutMs > 30_000 {
		timeout = time.Duration(cfg.TimeoutMs) * time.Millisecond
	}
	timeout = m.probeTimeoutNow(timeout)
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	// The resolved timeout is passed DOWN: a stored setting lives in the owner's
	// record, which the bridge (a separate process) cannot read, so without this
	// its own env lookup would silently override what the operator saved.
	cmd := exec.CommandContext(ctx, m.bridgeBin, "--server", cfg.Name, "--probe",
		"--probe-timeout-ms", strconv.Itoa(int(timeout/time.Millisecond)))
	cmd.Stdin = bytes.NewReader(payload)
	stdout := cappedBuffer{limit: 1 << 20}
	stderr := cappedBuffer{limit: 64 << 10}
	cmd.WaitDelay = 3 * time.Second
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	cmd.Env = os.Environ()
	if err := cmd.Run(); err != nil {
		tail := redactConfigText(cfg, stderr.String())
		if len(tail) > 400 {
			tail = tail[len(tail)-400:]
		}
		if ctx.Err() != nil {
			return nil, nil, fmt.Errorf("validation timed out after %s (first run of npx/uvx servers downloads packages — raise NIF_MCP_PROBE_TIMEOUT_MS): %s", timeout, strings.TrimSpace(tail))
		}
		return nil, nil, fmt.Errorf("server did not validate: %s", strings.TrimSpace(tail))
	}
	var reply struct {
		OK      bool           `json:"ok"`
		Tools   []cachedTool   `json:"tools"`
		Prompts []cachedPrompt `json:"prompts"`
	}
	if stdout.overflow {
		return nil, nil, errors.New("probe result exceeded 1 MiB")
	}
	if err := json.Unmarshal(stdout.Bytes(), &reply); err != nil || !reply.OK {
		return nil, nil, fmt.Errorf("probe produced no usable result: %s", strings.TrimSpace(stdout.String()))
	}
	candidate := *cfg
	candidate.Tools = reply.Tools
	candidate.Prompts = reply.Prompts
	if _, err := contractNames(&candidate); err != nil {
		return nil, nil, err
	}
	return reply.Tools, reply.Prompts, nil
}

// spawnBridge asks core to supervise mcp-<name>. Idempotent: an already
// supervised bridge (boot restore) is fine.
func (m *manager) spawnBridge(name string) error {
	_, err := m.comp.RequestOK("core", "spawn", map[string]any{
		"name":   "mcp-" + name,
		"binary": m.bridgeBin,
		"args":   []string{"--server", name},
	}, 30*time.Second)
	if err != nil && !strings.Contains(err.Error(), "already supervised") {
		return err
	}
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		snap, e := m.comp.RequestOK("core", "catalog", map[string]any{"op": "snapshot"}, time.Second)
		if e == nil {
			var catalog struct {
				Components []struct {
					Name string `json:"name"`
				} `json:"components"`
			}
			if json.Unmarshal(snap, &catalog) == nil {
				for _, c := range catalog.Components {
					if c.Name == "mcp-"+name {
						return nil
					}
				}
			}
		}
		time.Sleep(100 * time.Millisecond)
	}
	return errors.New("bridge did not register within 15s; inspect var/logs/mcp-" + name + ".log")
}

// stopBridge kills (and, with removeRecord, un-persists) the bridge.
func (m *manager) stopBridge(name string, removeRecord bool) error {
	op := "kill"
	if removeRecord {
		op = "remove"
	}
	_, err := m.comp.RequestOK("core", op, map[string]any{"name": "mcp-" + name}, 30*time.Second)
	if err != nil && (strings.Contains(err.Error(), "no such component") ||
		strings.Contains(err.Error(), "not found")) {
		return nil
	}
	return err
}

func (m *manager) add(_ *sdk.Component, raw json.RawMessage) (any, error) {
	cfg, present, err := parseConfig(raw)
	if err != nil {
		return nil, err
	}
	if present["enabled"] && !*cfg.Enabled {
		// Storing a disabled server is legitimate; validation still runs so
		// typos do not persist silently? No — a disabled server is a parked
		// config: skip the probe, skip the spawn.
		if err := m.validate(&cfg); err != nil {
			return nil, err
		}
		if _, err := m.comp.StoreGet(kindMCP, cfg.Name, 10*time.Second); err == nil {
			return nil, fmt.Errorf("server %q is already configured (use mcp_edit)", cfg.Name)
		} else if !isNotFound(err) {
			return nil, err
		}
		if err := m.validateNamespace(&cfg); err != nil {
			return nil, err
		}
		if _, err := m.comp.StorePut(kindMCP, cfg.Name, cfg, 0, 10*time.Second); err != nil {
			return nil, err
		}
		return map[string]any{"ok": true, "name": cfg.Name, "stored": true, "enabled": false}, nil
	}
	if err := m.validate(&cfg); err != nil {
		return nil, err
	}
	if _, err := m.comp.StoreGet(kindMCP, cfg.Name, 10*time.Second); err == nil {
		return nil, fmt.Errorf("server %q is already configured (use mcp_edit)", cfg.Name)
	} else if !isNotFound(err) {
		return nil, err
	}
	// Advisory package lookup BEFORE the probe: the probe runs npx/uvx, which
	// downloads the package and runs its install scripts. The findings never
	// refuse — they ride the result's warnings and a leading text line.
	pkgFindings := m.checkPackages(&cfg)
	tools, prompts, err := m.probe(&cfg)
	if err != nil {
		// The probe failing for a nonexistent/blocked package is the case the
		// advisory check matters most: the error is the only text the caller
		// sees, so the finding rides it.
		if len(pkgFindings) > 0 {
			return nil, fmt.Errorf("%s\n%w", summaryLine(pkgFindings,
				"MCP server \""+cfg.Name+"\""), err)
		}
		return nil, err
	}
	cfg.Tools = tools
	cfg.Prompts = prompts
	if err := m.validateNamespace(&cfg); err != nil {
		return nil, err
	}
	if _, err := m.comp.StorePut(kindMCP, cfg.Name, cfg, 0, 10*time.Second); err != nil {
		return nil, err
	}
	if err := m.spawnBridge(cfg.Name); err != nil {
		return map[string]any{"ok": true, "name": cfg.Name, "stored": true,
			"warning": fmt.Sprintf("stored but bridge did not start: %v", err)}, nil
	}
	out := m.addResult(&cfg)
	if mm, ok := out.(map[string]any); ok {
		m.attachWarnings(mm, &cfg, pkgFindings)
	}
	return out, nil
}

// checkPackages runs the advisory registry lookup for the npx/uvx spec a
// stdio config names, if any. Configuration comes from the mcp.packages
// domain (stored values only; the env var is the migration path for the
// timeout, never a second knob).
func (m *manager) checkPackages(cfg *serverConfig) []checkFinding {
	if cfg.Type != "" && cfg.Type != "stdio" {
		return nil
	}
	spec, ok := checkPackageSpec(cfg.Command, cfg.Args)
	if !ok {
		return nil
	}
	values, _ := m.comp.LoadOwnerValues(m.packageOwner, 3*time.Second)
	return checkPackage(spec, packageSettingsFrom(values))
}

// attachWarnings puts the advisory findings on a result: the machine-readable
// `warnings` array plus a leading line of the `text` projection, which is
// both what the model reads first and the head a client's tool card shows.
// Nothing here changes the stored config, the cached contract or `ok`.
func (m *manager) attachWarnings(out map[string]any, cfg *serverConfig, pkg []checkFinding) {
	findings := append([]checkFinding{}, pkg...)
	findings = append(findings, inspectContract(cfg.Tools, cfg.Prompts)...)
	if len(findings) == 0 {
		return
	}
	out["warnings"] = findings
	line := summaryLine(findings, "MCP server \""+cfg.Name+"\"")
	note, _ := out["note"].(string)
	if note != "" {
		out["text"] = line + "\n\n" + note
	} else {
		out["text"] = line
	}
}

func (m *manager) addResult(cfg *serverConfig) any {
	tools := make([]string, 0, len(cfg.Tools))
	for _, t := range cfg.Tools {
		tools = append(tools, prefixedToolName(cfg.Name, t.Name))
	}
	return map[string]any{
		"ok": true, "name": cfg.Name, "type": cfg.Type, "stored": true,
		"component": "mcp-" + cfg.Name, "tools": tools, "toolCount": len(tools),
		"note": "tools are on-demand: discover {component: \"" + "mcp-" + cfg.Name +
			"\"} for schemas, invoke to call; the MCP session starts lazily on first call",
	}
}

func (m *manager) edit(_ *sdk.Component, raw json.RawMessage) (any, error) {
	cfg, present, err := parseConfig(raw)
	if err != nil {
		return nil, err
	}
	name := cfg.Name
	if err := validateName(name); err != nil {
		return nil, err
	}
	item, err := m.comp.StoreGet(kindMCP, name, 10*time.Second)
	if err != nil {
		if isNotFound(err) {
			return nil, fmt.Errorf("no such server: %q (use mcp_add)", name)
		}
		return nil, err
	}
	var current serverConfig
	if err := json.Unmarshal(item.Value, &current); err != nil {
		return nil, err
	}
	// Merge: provided fields replace, omitted fields keep. Name and the
	// cached tools are not editable (identity + bridge-owned cache).
	currentName := current.Name
	mergeConfig(&current, cfg, present)
	current.Name = currentName
	if err := m.validate(&current); err != nil {
		return nil, err
	}
	disabled := current.Enabled != nil && !*current.Enabled
	if !disabled {
		tools, prompts, err := m.probe(&current)
		if err != nil {
			return nil, fmt.Errorf("re-validation failed (record unchanged): %w", err)
		}
		current.Tools = tools
		current.Prompts = prompts
	}
	if err := m.validateNamespace(&current); err != nil {
		return nil, err
	}
	if _, err := m.comp.StorePut(kindMCP, name, current, item.Rev, 10*time.Second); err != nil {
		return nil, err
	}
	respawned := false
	if disabled {
		if err := m.stopBridge(name, true); err != nil {
			return nil, err
		}
	} else if err := m.stopBridge(name, false); err != nil {
		return map[string]any{"ok": true, "name": name, "stored": true,
			"warning": fmt.Sprintf("stored but old bridge is still running: %v", err)}, nil
	} else if err := m.spawnBridge(name); err != nil {
		return map[string]any{"ok": true, "name": name, "stored": true,
			"warning": fmt.Sprintf("stored but bridge did not restart: %v", err)}, nil
	} else {
		respawned = true
	}
	out := m.addResult(&current)
	if mm, ok := out.(map[string]any); ok {
		mm["respawned"] = respawned
		mm["enabled"] = !disabled
		m.attachWarnings(mm, &current, m.checkPackages(&current))
	}
	return out, nil
}

// mergeConfig applies present fields from src onto dst.
func mergeConfig(dst *serverConfig, src serverConfig, present map[string]bool) {
	applyStr := func(key string, target *string, val string) {
		if present[key] {
			*target = val
		}
	}
	applyStr("type", &dst.Type, src.Type)
	applyStr("command", &dst.Command, src.Command)
	applyStr("cwd", &dst.Cwd, src.Cwd)
	applyStr("url", &dst.URL, src.URL)
	applyStr("approval", &dst.Approval, src.Approval)
	applyStr("expose", &dst.Expose, src.Expose)
	applyStr("effect", &dst.Effect, src.Effect)
	applyStr("concurrency", &dst.Concurrency, src.Concurrency)
	if present["args"] {
		dst.Args = src.Args
	}
	if present["env"] {
		dst.Env = src.Env
	}
	if present["headers"] {
		dst.Headers = src.Headers
	}
	if present["timeoutMs"] {
		dst.TimeoutMs = src.TimeoutMs
	}
	if present["idleMs"] {
		dst.IdleMs = src.IdleMs
	}
	if src.Enabled != nil {
		dst.Enabled = src.Enabled
	}
}

func (m *manager) remove(_ *sdk.Component, raw json.RawMessage) (any, error) {
	var args struct {
		Name string `json:"name"`
	}
	if err := json.Unmarshal(raw, &args); err != nil {
		return nil, fmt.Errorf("bad arguments: %w", err)
	}
	name := args.Name
	if err := validateName(name); err != nil {
		return nil, err
	}
	if _, err := m.comp.StoreGet(kindMCP, name, 10*time.Second); err != nil {
		if isNotFound(err) {
			return nil, fmt.Errorf("no such server: %q", name)
		}
		return nil, err
	}
	// core remove = kill + delete the persisted component record, so the
	// bridge does not resurrect on the next boot.
	if err := m.stopBridge(name, true); err != nil {
		return map[string]any{"ok": true, "name": name,
			"warning": fmt.Sprintf("record retained because bridge stop failed: %v", err)}, nil
	}
	if err := m.comp.StoreDel(kindMCP, name, 10*time.Second); err != nil {
		return nil, err
	}
	return map[string]any{"ok": true, "name": name, "removed": true}, nil
}

func (m *manager) refresh(_ *sdk.Component, raw json.RawMessage) (any, error) {
	var args struct {
		Name string `json:"name"`
	}
	if err := json.Unmarshal(raw, &args); err != nil {
		return nil, fmt.Errorf("bad arguments: %w", err)
	}
	name := args.Name
	if err := validateName(name); err != nil {
		return nil, err
	}
	status, err := m.bridgeStatus(name, "refresh", 65*time.Second)
	if err != nil {
		return nil, err
	}
	return map[string]any{"ok": true, "name": name, "bridge": status}, nil
}

// bridgeStatus calls the bridge's hidden status tool directly over NATS
// (component-to-component calls may target hidden tools).
func (m *manager) bridgeStatus(server, op string, timeout time.Duration) (any, error) {
	component := "mcp-" + server
	return m.comp.RequestOK(component, prefixedToolName(server, "")+"bridge_status",
		map[string]any{"op": op}, timeout)
}

func isNotFound(err error) bool {
	return err != nil && strings.Contains(err.Error(), "not found")
}

// search browses the official MCP Registry. Installable entries carry ready
// mcp_add arguments; the caller still goes through mcp_add (validation +
// approval) — browsing never mutates anything.
func (m *manager) search(_ *sdk.Component, raw json.RawMessage) (any, error) {
	var args struct {
		Query string `json:"query"`
		Limit int    `json:"limit"`
	}
	if err := json.Unmarshal(raw, &args); err != nil {
		return nil, fmt.Errorf("bad arguments: %w", err)
	}
	entries, err := registrySearch(args.Query, args.Limit)
	if err != nil {
		return nil, err
	}
	return map[string]any{
		"ok": true, "query": strings.TrimSpace(args.Query),
		"entries": entries, "count": len(entries),
		"note": "installable entries: call mcp_add with name=" + "\"<your-name>\"" +
			" plus the entry's type/command/args/url (name suggestion: last path segment)",
	}, nil
}
