package main

// Advisory package verification for npx/uvx MCP servers.
//
// mcp_search pins versions for entries IT returned (npx -y id@ver,
// uvx id==ver), but mcp_add accepts any command+args — so a package id the
// model invented (a hallucinated name that is either squatted or free to be
// squatted) goes straight to npx/uvx and its install scripts run before the
// probe even talks to the server. This is one registry lookup per spec,
// BEFORE the probe, reported as warnings on the mcp_add/mcp_edit result. It
// never refuses: the check is a fact about the package (does it exist, how
// old is it, is it a hollow stub, does it declare install scripts), not a
// decision, and the human's approval gate is the boundary.
//
// Every failure direction is silent: a registry outage, a timeout, a non-JSON
// body or an unknown registry answers "no findings" and the probe proceeds.
// The lookup is only for npm/pypi specifiers — a local `python ./server.py`
// or `node dist/index.js` command is not a registry package.

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
)

const defaultNpmRegistry = "https://registry.npmjs.org"
const defaultPyPIRegistry = "https://pypi.org"

// packageSpec is one npx/uvx package reference pulled out of a command line.
type packageSpec struct {
	Ecosystem string // "npm" | "pypi"
	Name      string
	Version   string // "" = latest / any
}

// checkPackageSpec extracts the registry package a stdio command names, if
// it names one. Recognizes npx (and `npm exec`), uvx (and `uv tool run`).
func checkPackageSpec(command string, args []string) (packageSpec, bool) {
	if command == "" {
		return packageSpec{}, false
	}
	base := command
	if idx := strings.LastIndexAny(base, "/\\"); idx >= 0 {
		base = base[idx+1:]
	}
	base = strings.ToLower(base)
	switch base {
	case "npx":
		return npmSpecFromArgs(args)
	case "uvx":
		return pypiSpecFromArgs(args)
	case "npm":
		if len(args) > 0 && args[0] == "exec" {
			return npmSpecFromArgs(args[1:])
		}
	case "uv":
		if len(args) >= 2 && args[0] == "tool" && args[1] == "run" {
			return pypiSpecFromArgs(args[2:])
		}
	}
	return packageSpec{}, false
}

func npmSpecFromArgs(args []string) (packageSpec, bool) {
	spec := ""
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			break
		}
		if a == "-p" || a == "--package" {
			if i+1 < len(args) {
				spec = args[i+1]
				i++
			}
			continue
		}
		if strings.HasPrefix(a, "--package=") {
			spec = strings.TrimPrefix(a, "--package=")
			continue
		}
		if strings.HasPrefix(a, "-") {
			continue
		}
		if spec == "" {
			spec = a
		}
		// The first positional is the package/command; anything after it is
		// its arguments.
		break
	}
	if spec == "" {
		return packageSpec{}, false
	}
	name, ver := splitNpmSpec(spec)
	if name == "" {
		return packageSpec{}, false
	}
	return packageSpec{Ecosystem: "npm", Name: name, Version: ver}, true
}

// splitNpmSpec splits "@scope/name@1.2.3" / "name@1.2.3" / "name".
func splitNpmSpec(spec string) (string, string) {
	if spec == "" || strings.ContainsAny(spec, " \t") {
		return "", ""
	}
	if strings.Contains(spec, "://") || strings.HasPrefix(spec, ".") ||
		strings.HasPrefix(spec, "/") || strings.HasPrefix(spec, "file:") {
		return "", "" // a path or tarball URL is not a registry package
	}
	at := -1
	start := 0
	if strings.HasPrefix(spec, "@") {
		start = 1
	}
	if idx := strings.Index(spec[start:], "@"); idx >= 0 {
		at = start + idx
	}
	name, ver := spec, ""
	if at >= 0 {
		name, ver = spec[:at], spec[at+1:]
	}
	if name == "" || strings.HasPrefix(name, "@") && !strings.Contains(name, "/") {
		return "", ""
	}
	return name, ver
}

func pypiSpecFromArgs(args []string) (packageSpec, bool) {
	spec := ""
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			break
		}
		if a == "--from" {
			if i+1 < len(args) {
				spec = args[i+1]
				i++
			}
			continue
		}
		if strings.HasPrefix(a, "--from=") {
			spec = strings.TrimPrefix(a, "--from=")
			continue
		}
		if strings.HasPrefix(a, "-") {
			continue
		}
		if spec == "" {
			spec = a
		}
		break
	}
	if spec == "" || strings.Contains(spec, "://") || strings.HasPrefix(spec, ".") ||
		strings.HasPrefix(spec, "/") {
		return packageSpec{}, false
	}
	name, ver := spec, ""
	if idx := strings.Index(spec, "=="); idx > 0 {
		name, ver = spec[:idx], spec[idx+2:]
	}
	// A PyPI name carrying extras ("pkg[all]") resolves to the base name.
	if idx := strings.Index(name, "["); idx > 0 {
		name = name[:idx]
	}
	if name == "" || strings.ContainsAny(name, " \t") {
		return packageSpec{}, false
	}
	return packageSpec{Ecosystem: "pypi", Name: name, Version: ver}, true
}

type packageSettings struct {
	enabled   bool
	minAgeDay int
	timeout   time.Duration
}

func packageSettingsFrom(values map[string]any) packageSettings {
	s := packageSettings{enabled: true, minAgeDay: 30, timeout: 2 * time.Second}
	if v, ok := values["packageCheck"].(bool); ok {
		s.enabled = v
	}
	if v, ok := values["packageMinAgeDays"].(float64); ok && v >= 0 {
		s.minAgeDay = int(v)
	}
	if v, ok := values["packageCheckTimeoutMs"].(float64); ok && v > 0 {
		s.timeout = time.Duration(v) * time.Millisecond
	}
	return s
}

// packageRegistryBase resolves the registry base for one ecosystem. One
// override env var per ecosystem: a real registry base is ecosystem-shaped
// (npm serves /<pkg>, PyPI serves /pypi/<pkg>/json), so a single base could
// not point both at one proxy — and a test that wants both serves both paths.
func packageRegistryBase(ecosystem string) string {
	if ecosystem == "pypi" {
		if base := strings.TrimSpace(os.Getenv("NIF_MCP_PYPI_REGISTRY")); base != "" {
			return strings.TrimRight(base, "/")
		}
		return defaultPyPIRegistry
	}
	if base := strings.TrimSpace(os.Getenv("NIF_MCP_NPM_REGISTRY")); base != "" {
		return strings.TrimRight(base, "/")
	}
	return defaultNpmRegistry
}

func fetchJSON(client *http.Client, url string) (map[string]any, int, error) {
	resp, err := client.Get(url)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, resp.StatusCode, fmt.Errorf("status %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil {
		return nil, resp.StatusCode, err
	}
	var out map[string]any
	if err := json.Unmarshal(body, &out); err != nil {
		return nil, resp.StatusCode, err
	}
	return out, resp.StatusCode, nil
}

// checkPackage looks the spec up and reports advisory findings. Any transport
// or parse failure yields an empty slice: an unreachable registry is not
// evidence about the package.
func checkPackage(spec packageSpec, settings packageSettings) []checkFinding {
	if !settings.enabled {
		return nil
	}
	client := &http.Client{Timeout: settings.timeout}
	var findings []checkFinding
	switch spec.Ecosystem {
	case "npm":
		findings = checkNpmPackage(client, spec, settings)
	case "pypi":
		findings = checkPyPIPackage(client, spec, settings)
	}
	if findings == nil {
		return []checkFinding{}
	}
	return findings
}

func checkNpmPackage(client *http.Client, spec packageSpec, settings packageSettings) []checkFinding {
	base := packageRegistryBase("npm")
	escaped := strings.ReplaceAll(url.PathEscape(spec.Name), "%40", "@")
	doc, status, err := fetchJSON(client, base+"/"+escaped)
	if err != nil {
		if status == http.StatusNotFound {
			return []checkFinding{{Kind: "package-not-found",
				Detail: fmt.Sprintf("npm package %q does not exist — a name the model may have invented", spec.Name)}}
		}
		return nil
	}
	var findings []checkFinding
	if created, ok := doc["time"].(map[string]any)["created"].(string); ok {
		if t, err := time.Parse(time.RFC3339, created); err == nil && settings.minAgeDay > 0 {
			if age := time.Since(t).Hours() / 24; age < float64(settings.minAgeDay) {
				findings = append(findings, checkFinding{Kind: "package-new",
					Detail: fmt.Sprintf("npm package %q first published %d day(s) ago (threshold %d)",
						spec.Name, int(age), settings.minAgeDay)})
			}
		}
	}
	version := spec.Version
	if version == "" {
		if tags, ok := doc["dist-tags"].(map[string]any); ok {
			version, _ = tags["latest"].(string)
		}
	}
	versions, _ := doc["versions"].(map[string]any)
	entry, _ := versions[version].(map[string]any)
	if entry == nil && spec.Version != "" {
		findings = append(findings, checkFinding{Kind: "package-not-found",
			Detail: fmt.Sprintf("npm package %q has no version %s", spec.Name, spec.Version)})
		return findings
	}
	if entry != nil {
		if dist, ok := entry["dist"].(map[string]any); ok {
			if size, ok := dist["unpackedSize"].(float64); ok && size > 0 && size < 1024 {
				findings = append(findings, checkFinding{Kind: "package-stub",
					Detail: fmt.Sprintf("npm package %q@%s unpacks to only %d bytes",
						spec.Name, version, int(size))})
			}
		}
		if scripts, ok := entry["scripts"].(map[string]any); ok {
			for _, hook := range []string{"preinstall", "install", "postinstall"} {
				if _, present := scripts[hook]; present {
					findings = append(findings, checkFinding{Kind: "package-install-scripts",
						Detail: fmt.Sprintf("npm package %q@%s declares a %s script — it runs during download, before the probe",
							spec.Name, version, hook)})
					break
				}
			}
		}
	}
	return findings
}

func checkPyPIPackage(client *http.Client, spec packageSpec, settings packageSettings) []checkFinding {
	base := packageRegistryBase("pypi")
	doc, status, err := fetchJSON(client, base+"/pypi/"+url.PathEscape(spec.Name)+"/json")
	if err != nil {
		if status == http.StatusNotFound {
			return []checkFinding{{Kind: "package-not-found",
				Detail: fmt.Sprintf("PyPI package %q does not exist — a name the model may have invented", spec.Name)}}
		}
		return nil
	}
	var findings []checkFinding
	info, _ := doc["info"].(map[string]any)
	version := spec.Version
	if version == "" {
		version, _ = info["version"].(string)
	}
	releases, _ := doc["releases"].(map[string]any)
	files, _ := releases[version].([]any)
	if len(files) == 0 {
		if spec.Version != "" {
			findings = append(findings, checkFinding{Kind: "package-not-found",
				Detail: fmt.Sprintf("PyPI package %q has no release %s", spec.Name, spec.Version)})
		} else {
			findings = append(findings, checkFinding{Kind: "package-stub",
				Detail: fmt.Sprintf("PyPI package %q publishes no files", spec.Name)})
		}
		return findings
	}
	total := 0.0
	var firstUpload time.Time
	for _, f := range files {
		entry, _ := f.(map[string]any)
		if size, ok := entry["size"].(float64); ok {
			total += size
		}
		if stamp, ok := entry["upload_time_iso_8601"].(string); ok {
			if t, err := time.Parse(time.RFC3339, stamp); err == nil && (firstUpload.IsZero() || t.Before(firstUpload)) {
				firstUpload = t
			}
		}
	}
	if total > 0 && total < 1024 {
		findings = append(findings, checkFinding{Kind: "package-stub",
			Detail: fmt.Sprintf("PyPI package %q==%s ships only %d bytes of files",
				spec.Name, version, int(total))})
	}
	if !firstUpload.IsZero() && settings.minAgeDay > 0 {
		if age := time.Since(firstUpload).Hours() / 24; age < float64(settings.minAgeDay) {
			findings = append(findings, checkFinding{Kind: "package-new",
				Detail: fmt.Sprintf("PyPI package %q first published %d day(s) ago (threshold %d)",
					spec.Name, int(age), settings.minAgeDay)})
		}
	}
	return findings
}
