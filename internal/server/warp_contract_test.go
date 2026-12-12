package server

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/astronaut808/awg-forge/internal/app"
	"github.com/astronaut808/awg-forge/internal/config"
	"github.com/astronaut808/awg-forge/internal/storage"
)

const warpContractRegistration = `{
	"id":"new-device", "token":"new-token",
	"config":{"client_id":"new-client", "interface":{"addresses":{"v4":"172.16.0.2/32"}},
	"peers":[{"public_key":"peer-key","endpoint":{"host":"warp.example.test:2408"}}]}
}`

const warpContractImport = `[Interface]
PrivateKey = private-key
Address = 172.16.0.2/32

[Peer]
PublicKey = peer-key
Endpoint = imported.example.test:2408`

type warpContractTransport func(*http.Request) (int, string)

func (transport warpContractTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	status, body := transport(req)
	return &http.Response{StatusCode: status, Body: io.NopCloser(strings.NewReader(body)), Request: req}, nil
}

func warpContractWeb(t *testing.T, cloud warpContractTransport) *web {
	t.Helper()
	cfg := config.Config{ConfigDir: t.TempDir(), ServerHost: "vpn.example.test", ExternalInterface: "eth0"}
	w := &web{cfg: cfg, service: app.New(cfg), idem: map[string]*idempotencyEntry{}}
	state, err := w.service.Init()
	if err != nil {
		t.Fatal(err)
	}
	state.Warp = config.Warp{
		InterfaceName: "warp0", DeviceID: "old-device", AccessToken: "old-token",
		PrivateKey: "private-key", PeerPublicKey: "peer-key", Endpoint: "old.example.test:2408", AddressV4: "172.16.0.2/32",
	}
	if err := storage.New(cfg.ConfigDir).Save(state); err != nil {
		t.Fatal(err)
	}
	previous := http.DefaultTransport
	t.Cleanup(func() { http.DefaultTransport = previous })
	http.DefaultTransport = cloud
	return w
}

func performWarpContractRequest(w *web, method, path, key, body string) *httptest.ResponseRecorder {
	request := httptest.NewRequest(method, "http://example.test/api/warp"+path, strings.NewReader(body))
	request.Header.Set("Origin", "http://example.test")
	request.Header.Set("Idempotency-Key", key)
	recorder := httptest.NewRecorder()
	w.warpAPI(recorder, request)
	return recorder
}

func TestAPIContractWarpDeleteFailureCanRetry(t *testing.T) {
	var calls int
	w := warpContractWeb(t, func(request *http.Request) (int, string) {
		calls++
		if request.Method != http.MethodDelete || !strings.HasSuffix(request.URL.Path, "/reg/old-device") {
			t.Error("delete did not address the stored registration")
		}
		if calls == 1 {
			return http.StatusServiceUnavailable, `{"errors":[{"message":"old-token"}]}`
		}
		return http.StatusNoContent, ""
	})
	first := performWarpContractRequest(w, http.MethodDelete, "", "first", "")
	var failure apiErrorResponse
	if err := json.Unmarshal(first.Body.Bytes(), &failure); err != nil {
		t.Fatal(err)
	}
	if first.Code != http.StatusBadRequest || failure.Code != "warp_delete_failed" || strings.Contains(first.Body.String(), "old-token") {
		t.Fatal("delete failure did not return the safe API error")
	}
	replay := performWarpContractRequest(w, http.MethodDelete, "", "first", "")
	if replay.Code != first.Code || replay.Body.String() != first.Body.String() || calls != 1 {
		t.Fatal("replay changed the failed response or repeated the remote call")
	}
	retry := performWarpContractRequest(w, http.MethodDelete, "", "retry", "")
	if retry.Code != http.StatusOK || calls != 2 {
		t.Fatalf("retry status = %d, remote calls = %d", retry.Code, calls)
	}
	state, err := w.service.State()
	if err != nil || state.Warp.Registered() || state.Warp.Configured() {
		t.Fatal("successful retry must clear the registration")
	}
}

func TestAPIContractWarpDeleteCanRetryAfterStateReloadFailure(t *testing.T) {
	var statePath string
	var calls int
	w := warpContractWeb(t, func(request *http.Request) (int, string) {
		if request.Method != http.MethodDelete || !strings.HasSuffix(request.URL.Path, "/reg/old-device") {
			t.Error("delete did not address the stored registration")
		}
		calls++
		if calls == 1 {
			if err := os.Remove(statePath); err != nil {
				t.Error(err)
				return http.StatusInternalServerError, ""
			}
			return http.StatusNoContent, ""
		}
		return http.StatusNotFound, ""
	})
	store := storage.New(w.cfg.ConfigDir)
	statePath = store.StatePath()
	initial, err := w.service.State()
	if err != nil {
		t.Fatal(err)
	}
	first := performWarpContractRequest(w, http.MethodDelete, "", "first", "")
	if _, err := os.Stat(statePath); first.Code != http.StatusBadRequest || !os.IsNotExist(err) {
		t.Fatal("delete must leave a missing state file alone after unregistering")
	}
	if err := store.Save(initial); err != nil {
		t.Fatal(err)
	}
	retry := performWarpContractRequest(w, http.MethodDelete, "", "retry", "")
	latest, err := store.Load()
	if retry.Code != http.StatusOK || calls != 2 || err != nil || latest.Warp.Configured() {
		t.Fatal("delete must clear restored local credentials when the remote device is already absent")
	}
}

func TestAPIContractWarpMutationResponseUsesCommittedSummary(t *testing.T) {
	importBody, err := json.Marshal(map[string]string{"config": warpContractImport})
	if err != nil {
		t.Fatal(err)
	}
	for _, operation := range []struct {
		path       string
		body       string
		endpoint   string
		registered bool
	}{
		{path: "/register", endpoint: "warp.example.test:2408", registered: true},
		{path: "/import", body: string(importBody), endpoint: "imported.example.test:2408"},
	} {
		t.Run(strings.TrimPrefix(operation.path, "/"), func(t *testing.T) {
			cleanupStarted := make(chan struct{})
			releaseCleanup := make(chan struct{})
			release := sync.OnceFunc(func() { close(releaseCleanup) })
			var inFlight sync.WaitGroup
			defer func() {
				release()
				inFlight.Wait()
			}()
			w := warpContractWeb(t, func(request *http.Request) (int, string) {
				switch {
				case request.Method == http.MethodPost && strings.HasSuffix(request.URL.Path, "/reg"):
					return http.StatusOK, warpContractRegistration
				case request.Method == http.MethodDelete && strings.HasSuffix(request.URL.Path, "/reg/old-device"):
					close(cleanupStarted)
					<-releaseCleanup
					return http.StatusNoContent, ""
				case request.Method == http.MethodDelete && strings.HasSuffix(request.URL.Path, "/reg/new-device"):
					return http.StatusNoContent, ""
				default:
					t.Error("unexpected WARP request in test")
					return http.StatusBadRequest, ""
				}
			})
			start := func(method, path, key, body string) <-chan *httptest.ResponseRecorder {
				result := make(chan *httptest.ResponseRecorder, 1)
				inFlight.Go(func() { result <- performWarpContractRequest(w, method, path, key, body) })
				return result
			}
			mutation := start(http.MethodPost, operation.path, "mutation", operation.body)
			select {
			case <-cleanupStarted:
			case <-time.After(5 * time.Second):
				t.Fatal("mutation did not reach old-device cleanup")
			}
			deleted := start(http.MethodDelete, "", "delete", "")
			select {
			case result := <-deleted:
				if result.Code != http.StatusOK {
					t.Fatalf("concurrent delete status = %d", result.Code)
				}
			case <-time.After(5 * time.Second):
				t.Fatal("concurrent delete blocked on old-device cleanup")
			}
			release()
			first := <-mutation
			var body struct {
				Warp app.WarpSummary `json:"warp"`
			}
			if err := json.Unmarshal(first.Body.Bytes(), &body); err != nil {
				t.Fatal(err)
			}
			if first.Code != http.StatusOK || !body.Warp.Configured || body.Warp.Endpoint != operation.endpoint || body.Warp.Registered != operation.registered {
				t.Fatalf("%s did not return the committed summary after a concurrent delete", operation.path)
			}
			replay := performWarpContractRequest(w, http.MethodPost, operation.path, "mutation", operation.body)
			if replay.Code != first.Code || replay.Body.String() != first.Body.String() {
				t.Fatal("idempotent replay changed the committed summary")
			}
		})
	}
}
