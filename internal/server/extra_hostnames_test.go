package server

import (
	"bytes"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"

	"github.com/telegramdesktop/tproxy-server/internal/config"
	"github.com/telegramdesktop/tproxy-server/internal/frame"
	"github.com/telegramdesktop/tproxy-server/internal/session"
)

const testAliasHost = "alias.example.com"

func newExtraHostnameServer(t *testing.T, backend string) *Server {
	t.Helper()
	secret, _ := hex.DecodeString("000102030405060708090a0b0c0d0e0f")
	application, _ := newConfiguredTestServer(t, backend, func(value *config.Config) {
		value.ExtraHostnames = []string{testAliasHost}
		*value = value.WithProfileSecretsForTest([][]byte{secret})
	})
	application.config.ExtraHostnames = []string{testAliasHost}
	application.config.Profiles = append([]config.Profile(nil), application.config.Profiles...)
	application.manager = session.NewManager(application.config, [32]byte{1})
	return application
}

func bridgeBootstrap(t *testing.T, body []byte) string {
	t.Helper()
	start := bytes.Index(body, []byte(`bootstrap="`))
	if start < 0 {
		t.Fatal("no bootstrap in the bridge page")
	}
	rest := body[start+len(`bootstrap="`):]
	if len(rest) < 43 {
		t.Fatal("truncated bootstrap in the bridge page")
	}
	return string(rest[:43])
}

func TestExtraHostnameIsIndependentOrigin(t *testing.T) {
	backend := startEchoBackend(t)
	application := newExtraHostnameServer(t, backend)
	defer application.Shutdown()
	hosted := httptest.NewServer(application.Handler())
	defer hosted.Close()

	secret, _ := hex.DecodeString("000102030405060708090a0b0c0d0e0f")
	alias := config.CapabilityString(config.DeriveCapability(testAliasHost, "", secret))

	// The alias serves its own public site.
	page := request(t, http.MethodGet, hosted.URL+"/", nil, "")
	page.Host = testAliasHost
	public := perform(t, hosted.Client(), page)
	if public.StatusCode != http.StatusOK || !bytes.Contains(readResponse(t, public), []byte("Operator Site")) {
		t.Fatalf("alias public site got %d", public.StatusCode)
	}

	// A bridge capability derived for the alias opens the bridge page and uses
	// the alias itself as the relay origin.
	bridge := request(t, http.MethodGet, hosted.URL+"/?bridge="+url.QueryEscape(alias), nil, "")
	bridge.Host = testAliasHost
	response := perform(t, hosted.Client(), bridge)
	body := readResponse(t, response)
	if response.StatusCode != http.StatusOK || !bytes.Contains(body, []byte("tproxy-init")) {
		t.Fatalf("alias bridge request got %d", response.StatusCode)
	}
	if !bytes.Contains(body, []byte(`https://`+testAliasHost+`/`)) {
		t.Fatalf("alias bridge page does not use the alias relay base: %s", body)
	}
	if bytes.Contains(body, []byte(`https://`+testHost+`/`)) {
		t.Fatal("alias bridge page still points at the primary hostname")
	}

	// The bootstrap issued through the alias creates a session on the alias.
	bootstrap := bridgeBootstrap(t, body)
	create := apiRequest(t, http.MethodPost, hosted.URL+"/api/v1/session", bootstrap, frame.Encode(frame.Hello, 0, []byte{1}))
	create.Host = testAliasHost
	create.Header.Set("Origin", "https://"+testAliasHost)
	created := perform(t, hosted.Client(), create)
	_ = readResponse(t, created)
	if created.StatusCode != http.StatusOK || created.Header.Get("X-Session-Token") == "" {
		t.Fatalf("alias session creation got %d", created.StatusCode)
	}
}

func TestExtraHostnameCapabilitiesStayBoundToTheirHost(t *testing.T) {
	backend := startEchoBackend(t)
	application := newExtraHostnameServer(t, backend)
	defer application.Shutdown()
	hosted := httptest.NewServer(application.Handler())
	defer hosted.Close()

	secret, _ := hex.DecodeString("000102030405060708090a0b0c0d0e0f")
	primary := config.CapabilityString(application.config.Profiles[0].Capability)
	alias := config.CapabilityString(config.DeriveCapability(testAliasHost, "", secret))
	if alias == primary {
		t.Fatal("alias and primary capabilities must differ")
	}

	// A capability minted for one hostname is not valid on the other: the
	// mismatched request must not open the bridge page. The echoed public site
	// is unchanged from an ordinary public request.
	for _, test := range []struct {
		name string
		host string
		cap  string
	}{
		{"primary capability on alias", testAliasHost, primary},
		{"alias capability on primary", testHost, alias},
	} {
		probe := request(t, http.MethodGet, hosted.URL+"/?bridge="+url.QueryEscape(test.cap), nil, "")
		probe.Host = test.host
		response := perform(t, hosted.Client(), probe)
		body := readResponse(t, response)
		if response.StatusCode == http.StatusNotFound && bytes.Contains(body, []byte("tproxy-init")) {
			t.Fatalf("%s opened a bridge page", test.name)
		}
		if response.StatusCode != http.StatusNotFound && bytes.Contains(body, []byte("tproxy-init")) {
			t.Fatalf("%s opened a bridge page on %d", test.name, response.StatusCode)
		}
	}

	// An unlisted host does not open the bridge even with an authentic alias
	// capability; it only sees the ordinary public page.
	unknown := request(t, http.MethodGet, hosted.URL+"/?bridge="+url.QueryEscape(alias), nil, "")
	unknown.Host = "other.example.com"
	response := perform(t, hosted.Client(), unknown)
	unknownBody := readResponse(t, response)
	if bytes.Contains(unknownBody, []byte("tproxy-init")) {
		t.Fatal("unlisted host opened the bridge page")
	}
}
