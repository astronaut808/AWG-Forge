package server

import (
	"context"
	"database/sql"
	"embed"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/astronaut808/awg-forge/internal/app"
	"github.com/astronaut808/awg-forge/internal/audit"
	"github.com/astronaut808/awg-forge/internal/backup"
	"github.com/astronaut808/awg-forge/internal/buildinfo"
	"github.com/astronaut808/awg-forge/internal/config"
	"github.com/astronaut808/awg-forge/internal/controlauth"
	"github.com/astronaut808/awg-forge/internal/doctor"
	"github.com/astronaut808/awg-forge/internal/nodeagent"
	"github.com/astronaut808/awg-forge/internal/sqldb"
	"github.com/astronaut808/awg-forge/internal/support"
	"github.com/astronaut808/awg-forge/internal/updates"
	"github.com/astronaut808/awg-forge/internal/webtls"
	"github.com/boombuler/barcode/qr"
)

//go:embed static/*
var staticFiles embed.FS

type web struct {
	cfg              config.Config
	service          *app.Service
	controlEnableMu  sync.Mutex
	controlReceipt   *app.ControlEnableReceipt
	controlReceiptID string
	controllerAuth   *controlauth.Service
	controllerDB     *sqldb.DB
	authMu           sync.RWMutex
	activating       atomic.Bool
	activationStop   chan struct{}
	sessions         []byte
	shutdown         context.Context
	tls              webtls.Runtime
	limits           map[string][]time.Time
	idem             map[string]*idempotencyEntry
	mu               sync.Mutex
}

const idempotencyTTL = 10 * time.Minute
const maxJSONBodyBytes = 1 << 20
const clientQRTargetSize = 1024
const clientQRQuietZoneModules = 4
const clientQRMinModulePixels = 4
const webReadHeaderTimeout = 10 * time.Second
const webReadTimeout = 30 * time.Second
const webWriteTimeout = 30 * time.Second
const webIdleTimeout = 60 * time.Second
const webShutdownTimeout = 15 * time.Second

type idempotencyEntry struct {
	status      int
	body        json.RawMessage
	fingerprint string
	createdAt   time.Time
	ready       chan struct{}
}

func Serve(cfg config.Config, service *app.Service, tlsRuntime webtls.Runtime, controllerAuth *controlauth.Service) error {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	return ServeContext(ctx, cfg, service, tlsRuntime, controllerAuth)
}

func ServeContext(ctx context.Context, cfg config.Config, service *app.Service, tlsRuntime webtls.Runtime, controllerAuth *controlauth.Service) (result error) {
	if err := cfg.ValidateWebUIAuth(); err != nil {
		return err
	}
	secret, err := service.SessionSecretContext(ctx)
	if err != nil {
		return err
	}
	serverContext, stopServer := context.WithCancel(ctx)
	defer stopServer()
	service.RuntimeLog().Info(ctx, "control", "control.start.checking", "checking committed control listener", nil)
	if err := service.StartControl(serverContext); err != nil {
		service.RuntimeLog().Info(context.Background(), "control", "control.start.unavailable", "control listener unavailable; local recovery required", nil)
	}
	defer func() { result = errors.Join(result, service.ShutdownControl()) }()
	if err := ctx.Err(); err != nil {
		return err
	}
	nodeDone := make(chan struct{})
	go func() {
		defer close(nodeDone)
		if err := nodeagent.Run(serverContext, service, cfg); err != nil && serverContext.Err() == nil {
			service.RuntimeLog().Info(context.Background(), "node", "node.agent.unavailable", "node connection unavailable; local forwarding continues", nil)
		}
	}()
	defer func() {
		stopServer()
		timer := time.NewTimer(15 * time.Second)
		defer timer.Stop()
		select {
		case <-nodeDone:
		case <-timer.C:
			result = errors.Join(result, errors.New("node worker shutdown did not finish"))
		}
	}()
	w := newWeb(serverContext, cfg, service, secret, tlsRuntime, controllerAuth)
	defer w.closeControllerDB()
	server := newHTTPServer(webUIAddress(cfg.WebUIHost, cfg.WebUIPort), newHandler(w))
	listener, err := net.Listen("tcp", server.Addr)
	if err != nil {
		return err
	}
	var acmeServer *http.Server
	var acmeListener net.Listener
	if tlsRuntime.ACMEHTTPHandler != nil {
		acmeServer = newHTTPServer(webtls.ACMEHTTPAddress, tlsRuntime.ACMEHTTPHandler)
		acmeListener, err = net.Listen("tcp", acmeServer.Addr)
		if err != nil {
			_ = listener.Close()
			return fmt.Errorf("ACME HTTP-01 listener: %w", err)
		}
	}

	go enforceExpiredClients(ctx, service)
	go collectTrafficHistory(ctx, cfg, service)
	relayChecksDone := make(chan struct{})
	go func() {
		defer close(relayChecksDone)
		service.RunRelayChecks(serverContext)
	}()
	defer func() {
		stopServer()
		<-relayChecksDone
	}()
	service.RuntimeLog().Info(context.Background(), "server", "server.workers.started", "runtime workers started", map[string]any{
		"expiration_enforcement": true,
		"traffic_history":        cfg.DatabaseMode == sqldb.ModeSQLite && cfg.ApplyConfig,
	})

	errCh := make(chan error, 2)
	go func() {
		if tlsRuntime.TLSConfig != nil {
			server.TLSConfig = tlsRuntime.TLSConfig
			service.RuntimeLog().Info(context.Background(), "server", "server.started", "web server started", map[string]any{"address": server.Addr, "tls_mode": tlsRuntime.Status.Mode})
			errCh <- server.ServeTLS(listener, "", "")
			return
		}
		service.RuntimeLog().Info(context.Background(), "server", "server.started", "web server started", map[string]any{"address": server.Addr, "tls_mode": webtls.ModeOff})
		errCh <- server.Serve(listener)
	}()
	if acmeServer != nil {
		go func() {
			service.RuntimeLog().Info(context.Background(), "server", "server.acme_http.started", "ACME HTTP-01 listener started", map[string]any{"address": acmeServer.Addr, "domain": tlsRuntime.Status.Domain, "ip": tlsRuntime.Status.IP})
			errCh <- acmeServer.Serve(acmeListener)
		}()
	}
	tlsRuntime.Start(ctx)

	select {
	case err := <-errCh:
		if errors.Is(err, http.ErrServerClosed) {
			return nil
		}
		return err
	case <-ctx.Done():
		stopServer()
		service.RuntimeLog().Info(context.Background(), "server", "server.shutdown.started", "web server shutdown started", nil)
		shutdownCtx, cancel := context.WithTimeout(context.Background(), webShutdownTimeout)
		defer cancel()
		if err := server.Shutdown(shutdownCtx); err != nil {
			return err
		}
		if acmeServer != nil {
			if err := acmeServer.Shutdown(shutdownCtx); err != nil {
				return err
			}
		}
		servers := 1
		if acmeServer != nil {
			servers++
		}
		for range servers {
			if err := <-errCh; err != nil && !errors.Is(err, http.ErrServerClosed) {
				return err
			}
		}
		service.RuntimeLog().Info(context.Background(), "server", "server.stopped", "web server stopped", nil)
		return nil
	}
}

func newWeb(shutdown context.Context, cfg config.Config, service *app.Service, secret string, tlsRuntime webtls.Runtime, controllerAuth *controlauth.Service) *web {
	return &web{cfg: cfg, service: service, controllerAuth: controllerAuth, activationStop: make(chan struct{}), sessions: []byte(secret), shutdown: shutdown, tls: tlsRuntime, limits: map[string][]time.Time{}, idem: map[string]*idempotencyEntry{}}
}

func newHTTPServer(addr string, handler http.Handler) *http.Server {
	return &http.Server{
		Addr:              addr,
		Handler:           handler,
		ReadHeaderTimeout: webReadHeaderTimeout,
		ReadTimeout:       webReadTimeout,
		WriteTimeout:      webWriteTimeout,
		IdleTimeout:       webIdleTimeout,
	}
}

func webUIAddress(host string, port int) string {
	return net.JoinHostPort(host, strconv.Itoa(port))
}

func newHandler(w *web) http.Handler {
	mux := http.NewServeMux()
	mux.Handle("/static/", w.securityHandler(http.FileServer(http.FS(staticFiles))))
	mux.HandleFunc("/", w.security(w.index))
	mux.HandleFunc("/api/login", w.security(w.loginAPI))
	mux.HandleFunc("/api/controller/login", w.security(w.loginAPI))
	mux.HandleFunc("/api/controller/login/recovery", w.security(w.controllerRecoveryLoginAPI))
	mux.HandleFunc("/api/auth/status", w.security(w.authStatusAPI))
	mux.HandleFunc("/api/auth/session", w.security(w.requireAuth(w.authSessionAPI)))
	mux.HandleFunc("/api/controller/setup", w.security(w.requireAuth(w.controllerSetupAPI)))
	mux.HandleFunc("/api/controller/activate", w.security(w.controllerActivateAPI))
	mux.HandleFunc("/api/controller/reauth", w.security(w.requireAuth(w.controllerReauthAPI)))
	mux.HandleFunc("/api/controller/recovery-codes", w.security(w.requireAuth(w.controllerRecoveryCodesAPI)))
	mux.HandleFunc("/api/controller/control/status", w.security(w.requireAuth(w.controlStatusAPI)))
	mux.HandleFunc("/api/controller/control/prepare", w.security(w.requireAuth(w.controlPrepareAPI)))
	mux.HandleFunc("/api/controller/control/backup", w.security(w.requireAuth(w.controlBackupAPI)))
	mux.HandleFunc("/api/controller/control/enable", w.security(w.requireAuth(w.controlEnableAPI)))
	mux.HandleFunc("/api/controller/control/disable", w.security(w.requireAuth(w.controlDisableAPI)))
	mux.HandleFunc("/api/controller/enrollments/invite", w.security(w.requireAuth(w.enrollmentInvitationAPI)))
	mux.HandleFunc("/api/controller/enrollments/status", w.security(w.requireAuth(w.enrollmentOnboardingStatusAPI)))
	mux.HandleFunc("/api/controller/enrollments/review", w.security(w.requireAuth(w.enrollmentReviewAPI)))
	mux.HandleFunc("/api/controller/enrollments/decide", w.security(w.requireAuth(w.enrollmentDecideAPI)))
	mux.HandleFunc("/api/controller/nodes", w.security(w.requireAuth(w.controllerNodesAPI)))
	mux.HandleFunc("/api/controller/nodes/", w.security(w.requireAuth(w.controllerNodesAPI)))
	mux.HandleFunc("/api/controller/installer-info", w.security(w.requireAuth(w.installerInfoAPI)))
	mux.HandleFunc("/api/logout", w.security(w.requireAuth(w.logoutAPI)))
	mux.HandleFunc("/api/state", w.security(w.requireAuth(w.stateAPI)))
	mux.HandleFunc("/api/server-name", w.security(w.requireAuth(w.serverNameAPI)))
	mux.HandleFunc("/api/events", w.security(w.requireAuth(w.eventsAPI)))
	mux.HandleFunc("/api/backup", w.security(w.requireAuth(w.backupAPI)))
	mux.HandleFunc("/api/doctor", w.security(w.requireAuth(w.doctorAPI)))
	mux.HandleFunc("/api/audit-log", w.security(w.requireAuth(w.auditLogAPI)))
	mux.HandleFunc("/api/traffic-summary", w.security(w.requireAuth(w.trafficSummaryAPI)))
	mux.HandleFunc("/api/firewall/repair", w.security(w.requireAuth(w.firewallRepairAPI)))
	mux.HandleFunc("/api/support-bundle", w.security(w.requireAuth(w.supportBundleAPI)))
	mux.HandleFunc("/api/updates", w.security(w.requireAuth(w.updatesAPI)))
	mux.HandleFunc("/api/restore/verify", w.security(w.requireAuth(w.restoreVerifyAPI)))
	mux.HandleFunc("/api/warp", w.security(w.requireAuth(w.warpAPI)))
	mux.HandleFunc("/api/warp/", w.security(w.requireAuth(w.warpAPI)))
	mux.HandleFunc("/api/tunnels/suggestion", w.security(w.requireAuth(w.tunnelSuggestionAPI)))
	mux.HandleFunc("/api/tunnels", w.security(w.requireAuth(w.tunnelsAPI)))
	mux.HandleFunc("/api/tunnels/", w.security(w.requireAuth(w.tunnelAPI)))
	mux.HandleFunc("/api/clients", w.security(w.requireAuth(w.clientsAPI)))
	mux.HandleFunc("/api/clients/", w.security(w.requireAuth(w.clientAPI)))
	mux.HandleFunc("/clients/config/", w.security(w.requireAuth(w.clientConfig)))
	return w.requestLog(mux)
}

func enforceExpiredClients(ctx context.Context, service *app.Service) {
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			_ = service.EnforceExpiredClients()
		}
	}
}

func collectTrafficHistory(ctx context.Context, cfg config.Config, service *app.Service) {
	if cfg.DatabaseMode != sqldb.ModeSQLite || !cfg.ApplyConfig {
		return
	}
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	for {
		collectTrafficHistoryOnce(cfg, service)
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func collectTrafficHistoryOnce(cfg config.Config, service *app.Service) {
	state, err := service.State()
	if err != nil {
		return
	}
	state, runtime := service.ClientRuntimeSnapshot(state)
	now := time.Now().UTC()
	var samples []sqldb.TrafficSample
	for _, tunnel := range state.Tunnels {
		for _, client := range tunnel.Clients {
			item, ok := runtime[tunnel.ID][client.ID]
			if !ok || !item.Present {
				continue
			}
			samples = append(samples, sqldb.TrafficSample{
				SampledAt:         now,
				TunnelID:          tunnel.ID,
				ClientID:          client.ID,
				RxBytes:           item.RxBytes,
				TxBytes:           item.TxBytes,
				LatestHandshakeAt: item.LastSeenAt,
				Present:           true,
			})
		}
	}
	recordCtx, cancel := context.WithTimeout(context.Background(), cfg.DatabaseQueryTimeout)
	err = sqldb.RecordTrafficSamples(recordCtx, cfg, samples)
	cancel()
	if err != nil && !errors.Is(err, sql.ErrNoRows) && !errors.Is(err, sqldb.ErrDisabled) {
		logBackgroundWarning(service, "traffic_history.record_failed", "traffic history sample write failed", nil, err)
		return
	}
	enforceTrafficLimits(context.Background(), cfg, service)
}

func enforceTrafficLimits(ctx context.Context, cfg config.Config, service *app.Service) {
	checkCtx, cancel := context.WithTimeout(ctx, cfg.DatabaseQueryTimeout)
	exceeded, err := sqldb.ListExceededTrafficLimits(checkCtx, cfg, time.Now().UTC())
	cancel()
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) || errors.Is(err, sqldb.ErrDisabled) {
			return
		}
		logBackgroundWarning(service, "traffic_limit.check_failed", "traffic limit check failed", nil, err)
		return
	}
	for _, item := range exceeded {
		_, err := service.DisableClientForTrafficLimit(item.ClientID, item.TotalBytes, item.LimitBytes, string(item.Period), app.TrafficLimitMarker{
			Mark: func() (bool, error) {
				markCtx, cancel := context.WithTimeout(ctx, cfg.DatabaseQueryTimeout)
				defer cancel()
				return sqldb.MarkExceededClientTrafficLimitBlocked(markCtx, cfg, item.TunnelID, item.ClientID, time.Now().UTC())
			},
			Clear: func() error {
				clearCtx, cancel := context.WithTimeout(context.Background(), cfg.DatabaseQueryTimeout)
				defer cancel()
				return sqldb.ClearClientTrafficLimitBlock(clearCtx, cfg, item.ClientID)
			},
		})
		if err != nil {
			event, message := "traffic_limit.enforce_failed", "traffic limit enforcement failed"
			if errors.Is(err, app.ErrTrafficLimitMarkerUnavailable) {
				event, message = "traffic_limit.block_mark_failed", "traffic limit block marker write failed"
			}
			logBackgroundWarning(service, event, message, map[string]any{
				"tunnel_id":            item.TunnelID,
				"client_id":            item.ClientID,
				"traffic_total_bytes":  item.TotalBytes,
				"traffic_limit_bytes":  item.LimitBytes,
				"traffic_limit_period": string(item.Period),
			}, err)
			continue
		}
	}

	blocksCtx, cancel := context.WithTimeout(ctx, cfg.DatabaseQueryTimeout)
	blocks, err := sqldb.ListTrafficLimitBlocks(blocksCtx, cfg)
	cancel()
	if err != nil {
		if !errors.Is(err, sql.ErrNoRows) && !errors.Is(err, sqldb.ErrDisabled) {
			logBackgroundWarning(service, "traffic_limit.release_check_failed", "traffic limit release check failed", nil, err)
		}
		return
	}
	for _, block := range blocks {
		_, err := service.EnableClientForTrafficLimitRelease(block.ClientID, string(block.Period), app.TrafficLimitReleaseMarker{
			CanRelease: func() (bool, error) {
				checkCtx, cancel := context.WithTimeout(ctx, cfg.DatabaseQueryTimeout)
				defer cancel()
				return sqldb.CanReleaseClientTrafficLimitBlock(checkCtx, cfg, block.TunnelID, block.ClientID, time.Now().UTC())
			},
			Clear: func() error {
				clearCtx, cancel := context.WithTimeout(ctx, cfg.DatabaseQueryTimeout)
				defer cancel()
				return sqldb.ClearClientTrafficLimitBlock(clearCtx, cfg, block.ClientID)
			},
		})
		if err != nil {
			event, message := "traffic_limit.release_failed", "traffic limit client release failed"
			if errors.Is(err, app.ErrTrafficLimitMarkerUnavailable) {
				event, message = "traffic_limit.release_mark_clear_failed", "traffic limit release marker unavailable"
			}
			logBackgroundWarning(service, event, message, map[string]any{"tunnel_id": block.TunnelID, "client_id": block.ClientID}, err)
		}
	}
}

func logBackgroundWarning(service *app.Service, event, message string, fields map[string]any, err error) {
	service.Audit().Log(context.Background(), audit.Event{Level: "warn", Event: event, Message: message, Fields: fields, Error: audit.Error(err)})
	service.RuntimeLog().Warn(context.Background(), "traffic", event, message, runtimeAuditFields(fields), err)
}

func (w *web) index(rw http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(rw, r)
		return
	}
	b, err := staticFiles.ReadFile("static/index.html")
	if err != nil {
		http.Error(rw, "ui unavailable", http.StatusInternalServerError)
		return
	}
	rw.Header().Set("Content-Type", "text/html; charset=utf-8")
	writeRawResponse(rw, b)
}

func (w *web) loginAPI(rw http.ResponseWriter, r *http.Request) {
	w.authMu.RLock()
	defer w.authMu.RUnlock()
	noStore(rw)
	if r.Method != http.MethodPost || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	if w.controllerAuth != nil {
		w.controllerLoginAPI(rw, r)
		return
	}
	if w.activating.Load() {
		writeOperationError(rw, http.StatusServiceUnavailable, "auth_transition", "authentication is changing")
		return
	}
	var req loginRequest
	if err := readJSON(rw, r, &req); err != nil {
		writeError(rw, http.StatusBadRequest, "invalid json")
		return
	}
	if w.cfg.Password == "" {
		w.setSession(rw, r)
		w.audit("info", "login.succeeded", "login succeeded without password", w.loginAuditFields(r), nil)
		writeJSON(rw, http.StatusOK, map[string]any{"ok": true})
		return
	}
	ip := w.clientIP(r)
	if !w.allowLogin(ip) {
		w.audit("warn", "login.rate_limited", "login rate limited", w.loginAuditFields(r), nil)
		writeError(rw, http.StatusTooManyRequests, "too many login attempts")
		return
	}
	username := config.DefaultWebUIUsername
	if req.Username != nil {
		username = *req.Username
	}
	usernameMatches := subtleCompare(username, w.cfg.WebUIUsernameOrDefault())
	passwordMatches := subtleCompare(req.Password, w.cfg.Password)
	if usernameMatches && passwordMatches {
		w.setSession(rw, r)
		w.audit("info", "login.succeeded", "login succeeded", w.loginAuditFields(r), nil)
		writeJSON(rw, http.StatusOK, map[string]any{"ok": true})
		return
	}
	w.audit("warn", "login.failed", "invalid password", w.loginAuditFields(r), nil)
	writeError(rw, http.StatusUnauthorized, "invalid password")
}

func (w *web) logoutAPI(rw http.ResponseWriter, r *http.Request) {
	noStore(rw)
	if r.Method != http.MethodPost || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	if w.controllerAuth != nil {
		cookie, err := r.Cookie("awg_forge_session")
		if err == nil {
			if err := w.controllerAuth.RevokeSession(r.Context(), cookie.Value, time.Now().UTC()); err != nil {
				writeOperationError(rw, http.StatusInternalServerError, "logout_failed", "logout failed")
				return
			}
		}
	}
	http.SetCookie(rw, sessionCookie(r, "", -1, w.sessionCookieSecure(r)))
	w.audit("info", "logout", "logout", nil, nil)
	writeJSON(rw, http.StatusOK, map[string]any{"ok": true})
}

func (w *web) stateAPI(rw http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeError(rw, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	state, err := w.service.State()
	if err != nil {
		writeError(rw, http.StatusInternalServerError, "state unavailable")
		return
	}
	writeJSON(rw, http.StatusOK, w.publicState(r.Context(), state))
}

func (w *web) serverNameAPI(rw http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPatch || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	w.withIdempotency(rw, r, "update-server-name", func() (int, any) {
		var req updateServerNameRequest
		if err := readJSON(rw, r, &req); err != nil {
			w.audit("warn", "server.name.rejected", "server name request rejected", map[string]any{"reason": "invalid json"}, err)
			return http.StatusBadRequest, errorPayload("invalid json")
		}
		if req.Name == nil {
			return http.StatusBadRequest, operationErrorPayload("server_name_invalid", "name is required")
		}
		name := strings.TrimSpace(*req.Name)
		if err := config.ValidateServerName(name); err != nil {
			return http.StatusBadRequest, operationErrorPayload("server_name_invalid", err.Error())
		}
		state, err := w.service.UpdateServerName(name)
		if err != nil {
			w.audit("warn", "server.name.rejected", "server name request rejected", nil, err)
			return http.StatusInternalServerError, operationErrorPayload("server_name_update_failed", "failed to update server name")
		}
		return http.StatusOK, map[string]any{"server_name": state.ServerName}
	})
}

func (w *web) eventsAPI(rw http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeError(rw, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	flusher, ok := rw.(http.Flusher)
	if !ok {
		writeError(rw, http.StatusInternalServerError, "streaming unsupported")
		return
	}
	// Bound each write so a stalled event client cannot hold the activation barrier forever.

	noStore(rw)
	rw.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
	rw.Header().Set("Connection", "keep-alive")
	rw.Header().Set("X-Accel-Buffering", "no")

	writeStateEvent := func() bool {
		_ = http.NewResponseController(rw).SetWriteDeadline(time.Now().Add(webWriteTimeout))
		state, err := w.service.State()
		if err != nil {
			writeServerSentEvent(rw, "error", []byte(`{"error":"state unavailable"}`))
			flusher.Flush()
			return false
		}
		body, err := json.Marshal(w.publicState(r.Context(), state))
		if err != nil {
			writeServerSentEvent(rw, "error", []byte(`{"error":"state unavailable"}`))
			flusher.Flush()
			return false
		}
		writeServerSentEvent(rw, "state", body)
		flusher.Flush()
		return true
	}

	if !writeStateEvent() {
		return
	}

	ticker := time.NewTicker(3 * time.Second)
	defer ticker.Stop()
	var shutdown <-chan struct{}
	if w.shutdown != nil {
		shutdown = w.shutdown.Done()
	}
	activationStop := w.activationStop
	for {
		select {
		case <-r.Context().Done():
			return
		case <-shutdown:
			return
		case <-activationStop:
			return
		case <-ticker.C:
			if !writeStateEvent() {
				return
			}
		}
	}
}

func (w *web) doctorAPI(rw http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeError(rw, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	results := doctor.Check(w.cfg, w.service)
	w.audit("info", "doctor.completed", "doctor completed", doctorSummaryFields(results), nil)
	writeJSON(rw, http.StatusOK, map[string]any{"results": results})
}

func (w *web) auditLogAPI(rw http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeError(rw, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	tail, _ := strconv.Atoi(r.URL.Query().Get("tail"))
	events, err := audit.ReadConfigured(r.Context(), w.cfg, audit.ReadOptions{
		Tail:  tail,
		Level: r.URL.Query().Get("level"),
		Event: r.URL.Query().Get("event"),
	})
	if err != nil {
		writeError(rw, http.StatusInternalServerError, "audit log unavailable")
		return
	}
	noStore(rw)
	writeJSON(rw, http.StatusOK, map[string]any{"events": events})
}

func (w *web) trafficSummaryAPI(rw http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeError(rw, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	if w.cfg.DatabaseMode != sqldb.ModeSQLite {
		noStore(rw)
		writeJSON(rw, http.StatusOK, map[string]any{"enabled": false, "rows": []sqldb.TrafficSummaryRow{}})
		return
	}
	rows, err := sqldb.ListTrafficSummary(r.Context(), w.cfg, time.Now().UTC())
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) || errors.Is(err, sqldb.ErrDisabled) {
			noStore(rw)
			writeJSON(rw, http.StatusOK, map[string]any{"enabled": false, "rows": []sqldb.TrafficSummaryRow{}})
			return
		}
		writeError(rw, http.StatusInternalServerError, "traffic summary unavailable")
		return
	}
	noStore(rw)
	writeJSON(rw, http.StatusOK, map[string]any{"enabled": true, "rows": rows})
}

func (w *web) firewallRepairAPI(rw http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	report, err := w.service.FirewallRepair()
	if err != nil {
		w.audit("error", "firewall.repair.failed", "firewall repair failed", nil, err)
		writeOperationError(rw, http.StatusInternalServerError, "firewall_repair_failed", "firewall repair failed")
		return
	}
	writeJSON(rw, http.StatusOK, map[string]any{"firewall": report})
}

func (w *web) warpAPI(rw http.ResponseWriter, r *http.Request) {
	path := strings.TrimPrefix(r.URL.Path, "/api/warp")
	switch {
	case path == "" && r.Method == http.MethodGet:
		state, err := w.service.State()
		if err != nil {
			writeError(rw, http.StatusInternalServerError, "state unavailable")
			return
		}
		writeJSON(rw, http.StatusOK, map[string]any{
			"warp":   w.service.WarpSummary(state),
			"status": w.service.WarpRuntimeStatus(state),
		})
	case path == "/import" && r.Method == http.MethodPost && w.validOrigin(r):
		w.withIdempotency(rw, r, "warp-import", func() (int, any) {
			var req warpImportRequest
			if err := readJSON(rw, r, &req); err != nil {
				return http.StatusBadRequest, errorPayload("invalid json")
			}
			_, err := w.service.ImportWarpConfig(req.Config)
			if err != nil {
				w.audit("warn", "warp.import.rejected", "WARP import request rejected", nil, err)
				return mutationErrorStatus(err, http.StatusBadRequest), operationErrorPayload("warp_import_failed", "failed to import WARP configuration")
			}
			state, _ := w.service.State()
			return http.StatusOK, map[string]any{"warp": w.service.WarpSummary(state)}
		})
	case path == "/register" && r.Method == http.MethodPost && w.validOrigin(r):
		w.withIdempotency(rw, r, "warp-register", func() (int, any) {
			if _, err := w.service.RegisterWarp(r.Context()); err != nil {
				w.audit("warn", "warp.register.rejected", "WARP registration request rejected", nil, err)
				return mutationErrorStatus(err, http.StatusBadRequest), operationErrorPayload("warp_register_failed", "failed to register WARP")
			}
			state, _ := w.service.State()
			return http.StatusOK, map[string]any{"warp": w.service.WarpSummary(state)}
		})
	case path == "/restart" && r.Method == http.MethodPost && w.validOrigin(r):
		w.withIdempotency(rw, r, "warp-restart", func() (int, any) {
			if err := w.service.RestartWarp(); err != nil {
				w.audit("warn", "warp.restart.rejected", "WARP restart request rejected", nil, err)
				return mutationErrorStatus(err, http.StatusBadRequest), operationErrorPayload("warp_restart_failed", "failed to restart WARP")
			}
			return http.StatusOK, map[string]any{"ok": true}
		})
	case path == "" && r.Method == http.MethodDelete && w.validOrigin(r):
		w.withIdempotency(rw, r, "warp-delete", func() (int, any) {
			if err := w.service.DeleteWarpConfig(r.Context()); err != nil {
				w.audit("warn", "warp.delete.rejected", "WARP delete request rejected", nil, err)
				return mutationErrorStatus(err, http.StatusBadRequest), operationErrorPayload("warp_delete_failed", "failed to delete WARP configuration")
			}
			return http.StatusOK, map[string]any{"ok": true}
		})
	default:
		writeError(rw, http.StatusMethodNotAllowed, "method not allowed")
	}
}

func (w *web) backupAPI(rw http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	var req backupRequest
	if err := readJSON(rw, r, &req); err != nil {
		writeError(rw, http.StatusBadRequest, "invalid json")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
	defer cancel()
	archive, err := backup.Create(ctx, w.cfg, w.service, req.Password, backup.Options{})
	if err != nil {
		writeOperationError(rw, http.StatusBadRequest, "backup_create_failed", "failed to create encrypted backup")
		w.audit("error", "backup.create.failed", "encrypted backup creation failed", nil, err)
		return
	}
	w.audit("info", "backup.created", "encrypted backup created", map[string]any{"name": archive.Name}, nil)
	noStore(rw)
	rw.Header().Set("Content-Type", "application/octet-stream")
	rw.Header().Set("Content-Disposition", `attachment; filename="`+archive.Name+`"`)
	writeRawResponse(rw, archive.Data)
}

func (w *web) supportBundleAPI(rw http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeError(rw, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 15*time.Second)
	defer cancel()
	bundle, err := support.Generate(ctx, w.cfg, w.service, support.Options{})
	if err != nil {
		w.audit("error", "support_bundle.failed", "support bundle creation failed", nil, err)
		writeOperationError(rw, http.StatusInternalServerError, "support_bundle_failed", "failed to create support bundle")
		return
	}
	w.audit("info", "support_bundle.created", "support bundle created", map[string]any{"name": bundle.Name}, nil)
	noStore(rw)
	rw.Header().Set("Content-Type", "application/zip")
	rw.Header().Set("Content-Disposition", `attachment; filename="`+bundle.Name+`"`)
	writeRawResponse(rw, bundle.Data)
}

func (w *web) updatesAPI(rw http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeError(rw, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 12*time.Second)
	defer cancel()
	report := updates.Check(ctx)
	w.audit("info", "updates.checked", "AmneziaWG update check completed", map[string]any{"components": len(report.Components)}, nil)
	writeJSON(rw, http.StatusOK, map[string]any{"updates": report})
}

func (w *web) restoreVerifyAPI(rw http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	noStore(rw)
	r.Body = http.MaxBytesReader(rw, r.Body, 64<<20)
	if err := r.ParseMultipartForm(64 << 20); err != nil {
		writeError(rw, http.StatusBadRequest, "invalid backup upload")
		return
	}
	if r.MultipartForm != nil {
		defer func() { _ = r.MultipartForm.RemoveAll() }()
	}
	password := r.FormValue("password")
	file, _, err := r.FormFile("backup")
	if err != nil {
		writeError(rw, http.StatusBadRequest, "backup file is required")
		return
	}
	defer func() { _ = file.Close() }()

	tmp, err := os.CreateTemp("", "awg-forge-restore-verify-*.afbackup")
	if err != nil {
		writeError(rw, http.StatusInternalServerError, "temporary file unavailable")
		return
	}
	tmpPath := tmp.Name()
	defer func() { _ = os.Remove(tmpPath) }()
	if _, err := io.Copy(tmp, file); err != nil {
		_ = tmp.Close()
		writeError(rw, http.StatusBadRequest, "backup upload failed")
		return
	}
	if err := tmp.Close(); err != nil {
		writeError(rw, http.StatusInternalServerError, "temporary file unavailable")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
	defer cancel()
	report, err := backup.Verify(ctx, w.cfg, password, tmpPath)
	if err != nil {
		w.audit("error", "restore.verify.failed", "backup verification failed", nil, err)
		writeOperationError(rw, http.StatusBadRequest, "backup_verification_failed", "backup verification failed")
		return
	}
	w.audit("info", "restore.verified", "backup verified", map[string]any{"tunnels": len(report.Tunnels), "clients": report.ClientCount}, nil)
	writeJSON(rw, http.StatusOK, map[string]any{"report": report})
}

func (w *web) tunnelsAPI(rw http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	w.withIdempotency(rw, r, "create-tunnel", func() (int, any) {
		var req createTunnelRequest
		if err := readJSON(rw, r, &req); err != nil {
			w.audit("warn", "tunnel.create.rejected", "tunnel creation request rejected", map[string]any{"reason": "invalid json"}, err)
			return http.StatusBadRequest, errorPayload("invalid json")
		}
		tunnel, err := w.service.CreateTunnelWithOptions(r.Context(), app.TunnelCreateOptions{
			ProfileID:     req.Profile,
			Name:          req.Name,
			EgressMode:    req.EgressMode,
			Subnet:        req.Subnet,
			Port:          req.Port,
			AutomaticPort: req.AutoPort,
		})
		if err != nil {
			w.audit("warn", "tunnel.create.rejected", "tunnel creation request rejected", map[string]any{"profile": req.Profile, "name": req.Name, "egress": req.EgressMode, "port": req.Port, "automatic_port": req.AutoPort, "subnet": req.Subnet}, err)
			return mutationErrorStatus(err, http.StatusBadRequest), operationErrorPayload("tunnel_create_failed", "failed to create tunnel")
		}
		return http.StatusCreated, map[string]any{"tunnel": publicTunnel(tunnel, app.TunnelStatus{})}
	})
}

func (w *web) tunnelSuggestionAPI(rw http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeError(rw, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	suggestion, err := w.service.SuggestTunnel(r.URL.Query().Get("profile"))
	if err != nil {
		writeOperationError(rw, http.StatusBadRequest, "invalid_protocol_profile", "invalid protocol profile")
		return
	}
	noStore(rw)
	writeJSON(rw, http.StatusOK, map[string]any{
		"suggestion": map[string]any{
			"name":           suggestion.Name,
			"port":           suggestion.ListenPort,
			"subnet":         suggestion.IPv4Subnet,
			"udp_port_range": suggestion.UDPPortRange,
		},
	})
}

func (w *web) tunnelAPI(rw http.ResponseWriter, r *http.Request) {
	parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/api/tunnels/"), "/")
	if len(parts) < 2 || parts[0] == "" {
		writeError(rw, http.StatusNotFound, "not found")
		return
	}
	id, action := parts[0], parts[1]
	switch action {
	case "relays":
		w.tunnelRelaysAPI(rw, r, id, parts[2:])
	case "settings":
		w.updateTunnelSettingsAPI(rw, r, id)
	case "delete":
		w.deleteTunnelAPI(rw, r, id)
	case "restart":
		w.restartTunnelAPI(rw, r, id)
	case "health":
		w.tunnelHealthAPI(rw, r, id)
	case "protocol":
		w.updateProtocolAPI(rw, r, id)
	case "regenerate":
		w.regenerateProtocolAPI(rw, r, id)
	default:
		writeError(rw, http.StatusNotFound, "not found")
	}
}

func (w *web) tunnelHealthAPI(rw http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodGet {
		writeError(rw, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	health, err := w.service.TunnelHealthByID(id, 2)
	if err != nil {
		writeOperationError(rw, http.StatusBadRequest, "tunnel_health_unavailable", "tunnel health unavailable")
		return
	}
	writeJSON(rw, http.StatusOK, map[string]any{"health": health})
}

func (w *web) updateTunnelSettingsAPI(rw http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodPatch || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	w.withIdempotency(rw, r, "update-tunnel-settings:"+id, func() (int, any) {
		var req updateTunnelSettingsRequest
		if err := readJSON(rw, r, &req); err != nil {
			w.audit("warn", "tunnel.settings.rejected", "tunnel settings request rejected", map[string]any{"tunnel_id": id, "reason": "invalid json"}, err)
			return http.StatusBadRequest, errorPayload("invalid json")
		}
		tunnel, err := w.service.UpdateTunnelSettingsContext(r.Context(), id, app.TunnelSettingsUpdate{
			Name:       req.Name,
			ServerHost: req.ServerHost,
			EgressMode: req.EgressMode,
			Subnet:     req.Subnet,
			DNS:        req.DNS,
			AllowedIPs: req.AllowedIPs,
			Keepalive:  req.Keepalive,
			MTU:        req.MTU,
			Port:       req.Port,
			Enabled:    req.Enabled,
		})
		if err != nil {
			w.audit("warn", "tunnel.settings.rejected", "tunnel settings request rejected", map[string]any{"tunnel_id": id, "name": req.Name, "port": req.Port, "subnet": req.Subnet, "enabled": req.Enabled}, err)
			return mutationErrorStatus(err, http.StatusBadRequest), operationErrorPayload("tunnel_settings_update_failed", "failed to update tunnel settings")
		}
		return http.StatusOK, map[string]any{"tunnel": publicTunnel(tunnel, app.TunnelStatus{})}
	})
}

func (w *web) deleteTunnelAPI(rw http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodDelete || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	w.withIdempotency(rw, r, "delete-tunnel:"+id, func() (int, any) {
		var req deleteTunnelRequest
		if err := readJSON(rw, r, &req); err != nil && !errors.Is(err, io.EOF) {
			w.audit("warn", "tunnel.delete.rejected", "tunnel delete request rejected", map[string]any{"tunnel_id": id, "reason": "invalid json"}, err)
			return http.StatusBadRequest, errorPayload("invalid json")
		}
		if err := w.service.DeleteTunnelWithConfirmation(id, req.ConfirmationName); err != nil {
			w.audit("warn", "tunnel.delete.rejected", "tunnel delete request rejected", map[string]any{"tunnel_id": id, "confirmation_provided": req.ConfirmationName != ""}, err)
			return mutationErrorStatus(err, http.StatusBadRequest), operationErrorPayload("tunnel_delete_failed", "failed to delete tunnel")
		}
		return http.StatusOK, map[string]any{"ok": true}
	})
}

func (w *web) restartTunnelAPI(rw http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodPost || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	w.withIdempotency(rw, r, "restart-tunnel:"+id, func() (int, any) {
		if err := w.service.RestartTunnelByID(id); err != nil {
			w.audit("warn", "tunnel.restart.rejected", "tunnel restart request rejected", map[string]any{"tunnel_id": id}, err)
			return mutationErrorStatus(err, http.StatusBadRequest), operationErrorPayload("tunnel_restart_failed", "failed to restart tunnel")
		}
		return http.StatusOK, map[string]any{"ok": true}
	})
}

func (w *web) updateProtocolAPI(rw http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodPatch || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	w.withIdempotency(rw, r, "update-protocol:"+id, func() (int, any) {
		var req updateProtocolRequest
		if err := readJSON(rw, r, &req); err != nil {
			w.audit("warn", "tunnel.protocol.rejected", "tunnel protocol request rejected", map[string]any{"tunnel_id": id, "reason": "invalid json"}, err)
			return http.StatusBadRequest, errorPayload("invalid json")
		}
		if err := w.service.UpdateTunnelProtocol(id, req.Profile, req.Params); err != nil {
			w.audit("warn", "tunnel.protocol.rejected", "tunnel protocol request rejected", map[string]any{"tunnel_id": id, "profile": req.Profile}, err)
			return mutationErrorStatus(err, http.StatusBadRequest), operationErrorPayload("tunnel_protocol_update_failed", "failed to update tunnel protocol")
		}
		return http.StatusOK, map[string]any{"ok": true}
	})
}

func (w *web) regenerateProtocolAPI(rw http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodPost || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	w.withIdempotency(rw, r, "regenerate-protocol:"+id, func() (int, any) {
		var req regenerateProtocolRequest
		if err := readJSON(rw, r, &req); err != nil {
			w.audit("warn", "tunnel.protocol_regenerate.rejected", "tunnel protocol regenerate request rejected", map[string]any{"tunnel_id": id, "reason": "invalid json"}, err)
			return http.StatusBadRequest, errorPayload("invalid json")
		}
		if err := w.service.RegenerateTunnelProtocol(id, req.Profile); err != nil {
			w.audit("warn", "tunnel.protocol_regenerate.rejected", "tunnel protocol regenerate request rejected", map[string]any{"tunnel_id": id, "profile": req.Profile}, err)
			return mutationErrorStatus(err, http.StatusBadRequest), operationErrorPayload("tunnel_protocol_regenerate_failed", "failed to regenerate tunnel protocol")
		}
		return http.StatusOK, map[string]any{"ok": true}
	})
}

func (w *web) clientsAPI(rw http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	w.withIdempotency(rw, r, "create-client", func() (int, any) {
		var req createClientRequest
		if err := readJSON(rw, r, &req); err != nil {
			w.audit("warn", "client.create.rejected", "client creation request rejected", map[string]any{"reason": "invalid json"}, err)
			return http.StatusBadRequest, errorPayload("invalid json")
		}
		expiresAt, err := parseOptionalAPITime(req.ExpiresAt)
		if err != nil {
			w.audit("warn", "client.create.rejected", "client creation request rejected", map[string]any{"tunnel_id": req.TunnelID, "client_name": req.Name, "reason": "invalid expires_at"}, err)
			return http.StatusBadRequest, errorPayload("invalid expires_at")
		}
		var limitBytesValue uint64
		hasLimit := false
		limitPeriod := sqldb.TrafficLimitPeriodLifetime
		if len(req.TrafficLimitBytes) > 0 {
			var err error
			limitBytesValue, hasLimit, err = parseTrafficLimitBytes(req.TrafficLimitBytes)
			if err != nil {
				w.audit("warn", "client.create.rejected", "client creation request rejected", map[string]any{"tunnel_id": req.TunnelID, "client_name": req.Name, "reason": "invalid limit"}, err)
				return http.StatusBadRequest, errorPayload("invalid traffic limit")
			}
		}
		if hasLimit {
			limitPeriod, err = parseTrafficLimitPeriod(req.TrafficLimitPeriod)
			if err != nil {
				w.audit("warn", "client.create.rejected", "client creation request rejected", map[string]any{"tunnel_id": req.TunnelID, "client_name": req.Name, "reason": "invalid limit period"}, err)
				return http.StatusBadRequest, errorPayload("invalid traffic limit period")
			}
		} else if req.TrafficLimitPeriod != "" {
			return http.StatusBadRequest, errorPayload("traffic limit period requires a limit")
		}
		if hasLimit {
			ctx, cancel := context.WithTimeout(r.Context(), w.cfg.DatabaseQueryTimeout)
			defer cancel()
			status, err := sqldb.Check(ctx, w.cfg)
			if err != nil || !status.Enabled || !status.Exists || status.SchemaVersion < sqldb.CurrentSchemaVersion {
				w.audit("warn", "client.create.rejected", "client creation request rejected", map[string]any{"tunnel_id": req.TunnelID, "client_name": req.Name, "reason": "traffic limit database unavailable"}, err)
				return http.StatusBadRequest, errorPayload("traffic limit database unavailable")
			}
		}
		options := app.ClientCreateOptions{ExpiresAt: expiresAt, RelayID: req.RelayID}
		limitPersistFailed := false
		if hasLimit {
			options.Persist = func(client config.Client) error {
				ctx, cancel := context.WithTimeout(r.Context(), w.cfg.DatabaseQueryTimeout)
				defer cancel()
				err := sqldb.SetClientTrafficLimitWithPeriod(ctx, w.cfg, client.TunnelID, client.ID, &limitBytesValue, limitPeriod)
				limitPersistFailed = err != nil
				return err
			}
			options.RollbackPersist = func(client config.Client) error {
				ctx, cancel := context.WithTimeout(context.Background(), w.cfg.DatabaseQueryTimeout)
				defer cancel()
				return sqldb.DeleteClientTrafficLimit(ctx, w.cfg, client.ID)
			}
		}
		client, err := w.service.AddClientToTunnelWithOptions(req.TunnelID, req.Name, options)
		if err != nil {
			w.audit("warn", "client.create.rejected", "client creation request rejected", map[string]any{"tunnel_id": req.TunnelID, "client_name": req.Name}, err)
			if limitPersistFailed {
				return http.StatusInternalServerError, errorPayload("traffic limit unavailable")
			}
			return mutationErrorStatus(err, http.StatusBadRequest), operationErrorPayload("client_create_failed", "failed to create client")
		}
		if hasLimit {
			w.audit("info", "client.traffic_limit.updated", "client traffic limit updated", map[string]any{"client_id": client.ID, "limit_set": true, "traffic_limit_period": limitPeriod}, nil)
		}
		return http.StatusCreated, map[string]any{"client": publicClient(client)}
	})
}

func (w *web) clientAPI(rw http.ResponseWriter, r *http.Request) {
	parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/api/clients/"), "/")
	if len(parts) < 2 || parts[0] == "" {
		writeError(rw, http.StatusNotFound, "not found")
		return
	}
	id, action := parts[0], parts[1]
	switch action {
	case "settings":
		w.updateClientSettingsAPI(rw, r, id)
	case "traffic-limit":
		w.updateClientTrafficLimitAPI(rw, r, id)
	case "enable":
		w.setClientEnabledAPI(rw, r, id, true)
	case "disable":
		w.setClientEnabledAPI(rw, r, id, false)
	case "delete":
		w.deleteClientAPI(rw, r, id)
	case "import-key":
		w.clientImportKeyAPI(rw, r, id)
	case "amnezia-vpn-qr-series":
		w.clientAmneziaVPNQRSeriesAPI(rw, r, id)
	case "amnezia-vpn-qr":
		w.clientAmneziaVPNQRAPI(rw, r, id)
	case "qr":
		w.clientQRAPI(rw, r, id)
	default:
		writeError(rw, http.StatusNotFound, "not found")
	}
}

func (w *web) updateClientSettingsAPI(rw http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodPatch || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	w.withIdempotency(rw, r, "update-client-settings:"+id, func() (int, any) {
		var req updateClientSettingsRequest
		if err := readJSON(rw, r, &req); err != nil {
			w.audit("warn", "client.settings.rejected", "client settings request rejected", map[string]any{"client_id": id, "reason": "invalid json"}, err)
			return http.StatusBadRequest, errorPayload("invalid json")
		}
		expiresAt, err := parseOptionalAPITime(req.ExpiresAt)
		if err != nil {
			w.audit("warn", "client.settings.rejected", "client settings request rejected", map[string]any{"client_id": id, "client_name": req.Name, "reason": "invalid expires_at"}, err)
			return http.StatusBadRequest, errorPayload("invalid expires_at")
		}
		client, err := w.service.UpdateClientSettingsWithOptions(id, app.ClientSettingsUpdate{Name: req.Name, Notes: req.Notes, ExpiresAt: expiresAt, RelayID: req.RelayID})
		if err != nil {
			w.audit("warn", "client.settings.rejected", "client settings request rejected", map[string]any{"client_id": id, "client_name": req.Name}, err)
			return mutationErrorStatus(err, http.StatusBadRequest), operationErrorPayload("client_settings_update_failed", "failed to update client settings")
		}
		return http.StatusOK, map[string]any{"client": publicClient(client)}
	})
}

func (w *web) updateClientTrafficLimitAPI(rw http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodPatch || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	w.withIdempotency(rw, r, "update-client-traffic-limit:"+id, func() (int, any) {
		var req updateClientTrafficLimitRequest
		if err := readJSON(rw, r, &req); err != nil {
			w.audit("warn", "client.traffic_limit.rejected", "client traffic limit request rejected", map[string]any{"client_id": id, "reason": "invalid json"}, err)
			return http.StatusBadRequest, errorPayload("invalid json")
		}
		limitBytesValue, hasLimit, err := parseTrafficLimitBytes(req.LimitBytes)
		if err != nil {
			w.audit("warn", "client.traffic_limit.rejected", "client traffic limit request rejected", map[string]any{"client_id": id, "reason": "invalid limit"}, err)
			return http.StatusBadRequest, errorPayload("invalid traffic limit")
		}
		var limitBytes *uint64
		limitPeriod := sqldb.TrafficLimitPeriodLifetime
		if hasLimit {
			limitBytes = &limitBytesValue
			limitPeriod, err = parseTrafficLimitPeriod(req.LimitPeriod)
			if err != nil {
				w.audit("warn", "client.traffic_limit.rejected", "client traffic limit request rejected", map[string]any{"client_id": id, "reason": "invalid period"}, err)
				return http.StatusBadRequest, errorPayload("invalid traffic limit period")
			}
		} else if req.LimitPeriod != "" {
			return http.StatusBadRequest, errorPayload("traffic limit period requires a limit")
		}
		tunnel, client, ok := w.findClientForAPI(id)
		if !ok {
			return http.StatusNotFound, errorPayload("client not found")
		}
		if err := w.service.UpdateClientTrafficLimit(r.Context(), tunnel.ID, client.ID, limitBytes, limitPeriod); err != nil {
			w.audit("warn", "client.traffic_limit.rejected", "client traffic limit request rejected", map[string]any{"client_id": id}, err)
			return mutationErrorStatus(err, http.StatusBadRequest), operationErrorPayload("traffic_limit_update_failed", "failed to update client traffic limit")
		}
		enforceTrafficLimits(r.Context(), w.cfg, w.service)
		w.audit("info", "client.traffic_limit.updated", "client traffic limit updated", map[string]any{"client_id": id, "limit_set": limitBytes != nil, "traffic_limit_period": limitPeriod}, nil)
		return http.StatusOK, map[string]any{"ok": true}
	})
}

func (w *web) setClientEnabledAPI(rw http.ResponseWriter, r *http.Request, id string, enabled bool) {
	if r.Method != http.MethodPost || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	action := "disable-client:"
	if enabled {
		action = "enable-client:"
	}
	w.withIdempotency(rw, r, action+id, func() (int, any) {
		if enabled {
			result, err := w.service.EnableClientWithTrafficLimit(r.Context(), id)
			if err != nil {
				fields := map[string]any{"client_id": id, "enabled": true}
				fallback := http.StatusNotFound
				if errors.Is(err, app.ErrTrafficLimitCheckUnavailable) {
					fields["reason"] = "traffic limit check failed"
					fallback = http.StatusBadRequest
				}
				w.audit("warn", "client.enabled_state.rejected", "client enabled state request rejected", fields, err)
				return mutationErrorStatus(err, fallback), operationErrorPayload("client_state_update_failed", "failed to update client state")
			}
			if result.Exceeded != nil {
				exceeded := result.Exceeded
				w.audit("warn", "client.enabled_state.rejected", "client enabled state request rejected", map[string]any{
					"client_id":            id,
					"enabled":              enabled,
					"reason":               "traffic limit exceeded",
					"traffic_total_bytes":  exceeded.TotalBytes,
					"traffic_limit_bytes":  exceeded.LimitBytes,
					"traffic_limit_period": string(exceeded.Period),
				}, nil)
				return http.StatusConflict, operationErrorPayload("traffic_limit_exceeded", "traffic limit exceeded; increase or clear the limit before enabling")
			}
			if result.MarkerClearError != nil {
				w.audit("warn", "client.traffic_limit_release_marker.clear_failed", "client traffic limit release marker clear failed", map[string]any{"client_id": id, "enabled": true}, result.MarkerClearError)
			}
			enforceTrafficLimits(r.Context(), w.cfg, w.service)
			return http.StatusOK, map[string]any{"ok": true}
		}
		changeErr := w.service.DisableClientManually(id, func() error {
			clearCtx, cancel := context.WithTimeout(r.Context(), w.cfg.DatabaseQueryTimeout)
			defer cancel()
			err := sqldb.ClearClientTrafficLimitBlock(clearCtx, w.cfg, id)
			if errors.Is(err, sqldb.ErrDisabled) || errors.Is(err, sql.ErrNoRows) {
				return nil
			}
			return err
		})
		if changeErr != nil {
			if errors.Is(changeErr, app.ErrTrafficLimitMarkerUnavailable) {
				w.audit("warn", "client.enabled_state.rejected", "client enabled state request rejected", map[string]any{"client_id": id, "enabled": false, "reason": "traffic limit marker clear failed"}, changeErr)
				return http.StatusServiceUnavailable, errorPayload("traffic limit marker unavailable; retry before disabling")
			}
			w.audit("warn", "client.enabled_state.rejected", "client enabled state request rejected", map[string]any{"client_id": id, "enabled": false}, changeErr)
			return mutationErrorStatus(changeErr, http.StatusNotFound), operationErrorPayload("client_state_update_failed", "failed to update client state")
		}
		return http.StatusOK, map[string]any{"ok": true}
	})
}

func (w *web) deleteClientAPI(rw http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodDelete || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	w.withIdempotency(rw, r, "delete-client:"+id, func() (int, any) {
		if err := w.service.RemoveClient(id); err != nil {
			w.audit("warn", "client.delete.rejected", "client delete request rejected", map[string]any{"client_id": id}, err)
			return mutationErrorStatus(err, http.StatusNotFound), operationErrorPayload("client_delete_failed", "failed to delete client")
		}
		ctx, cancel := context.WithTimeout(r.Context(), w.cfg.DatabaseQueryTimeout)
		defer cancel()
		if err := sqldb.DeleteClientTrafficLimit(ctx, w.cfg, id); err != nil && !errors.Is(err, sqldb.ErrDisabled) && !errors.Is(err, sql.ErrNoRows) {
			w.audit("warn", "client.traffic_limit_cleanup.failed", "client traffic limit cleanup failed", map[string]any{"client_id": id}, err)
		}
		return http.StatusOK, map[string]any{"ok": true}
	})
}

func (w *web) clientQRAPI(rw http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodGet {
		writeError(rw, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	ctx, err := w.service.PreviewClientExport(id)
	if err != nil {
		writeClientExportError(rw, r)
		return
	}
	code, err := qr.Encode(ctx.RenderedConf, qr.L, qr.Auto)
	if err != nil {
		w.audit("warn", "client.qr.rejected", "client QR generation failed", map[string]any{"client_id": id}, err)
		writeError(rw, http.StatusBadRequest, "client config is too large for QR")
		return
	}
	w.audit("info", "client.qr.viewed", "client config QR viewed", map[string]any{"client_id": id}, nil)
	if err := writeQRCodePNG(rw, code, configFilename(ctx.Client)+".png"); err != nil {
		w.audit("warn", "client.qr.write_failed", "client QR response write failed", map[string]any{"client_id": id}, err)
		return
	}
	w.service.RecordClientExport(ctx)
}

func (w *web) clientAmneziaVPNQRAPI(rw http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodGet {
		writeError(rw, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	ctx, err := w.service.PreviewClientExport(id)
	if err != nil {
		writeClientExportError(rw, r)
		return
	}
	if raw := r.URL.Query().Get("chunk"); raw != "" {
		chunkIndex, err := strconv.Atoi(raw)
		if err != nil || chunkIndex != 0 {
			writeError(rw, http.StatusBadRequest, "invalid QR chunk")
			return
		}
	}
	payload, err := buildAmneziaVPNQRPayload(ctx)
	if err != nil {
		w.audit("warn", "client.amneziavpn_qr.rejected", "client AmneziaVPN QR generation failed", map[string]any{"client_id": id}, err)
		writeError(rw, http.StatusBadRequest, "client AmneziaVPN QR payload could not be built")
		return
	}
	code, err := qr.Encode(payload, qr.L, qr.Auto)
	if err != nil {
		w.audit("warn", "client.amneziavpn_qr.rejected", "client AmneziaVPN QR generation failed", map[string]any{"client_id": id}, err)
		writeError(rw, http.StatusBadRequest, "client AmneziaVPN QR is too large")
		return
	}
	w.audit("info", "client.amneziavpn_qr.viewed", "client AmneziaVPN import QR viewed", map[string]any{"client_id": id}, nil)
	rw.Header().Set("X-QR-Chunk", "1")
	rw.Header().Set("X-QR-Chunks", "1")
	if err := writeQRCodePNG(rw, code, fmt.Sprintf("%s-amneziavpn.png", configFilename(ctx.Client))); err != nil {
		w.audit("warn", "client.amneziavpn_qr.write_failed", "client AmneziaVPN QR response write failed", map[string]any{"client_id": id}, err)
		return
	}
	w.service.RecordClientExport(ctx)
}

func (w *web) clientAmneziaVPNQRSeriesAPI(rw http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodGet {
		writeError(rw, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	if _, err := w.service.PreviewClientExport(id); err != nil {
		writeClientExportError(rw, r)
		return
	}
	writeJSON(rw, http.StatusOK, map[string]any{"chunks": 1})
}

func writeQRCodePNG(rw http.ResponseWriter, code image.Image, filename string) error {
	noStore(rw)
	rw.Header().Set("Content-Type", "image/png")
	rw.Header().Set("Content-Disposition", `inline; filename="`+filename+`"`)
	return png.Encode(rw, renderQRCodeImage(code))
}

func renderQRCodeImage(code image.Image) image.Image {
	bounds := code.Bounds()
	modulesX := bounds.Dx()
	modulesY := bounds.Dy()
	largest := modulesX
	if modulesY > largest {
		largest = modulesY
	}
	modulePixels := clientQRTargetSize / (largest + clientQRQuietZoneModules*2)
	if modulePixels < clientQRMinModulePixels {
		modulePixels = clientQRMinModulePixels
	}

	width := (modulesX + clientQRQuietZoneModules*2) * modulePixels
	height := (modulesY + clientQRQuietZoneModules*2) * modulePixels
	dst := image.NewRGBA(image.Rect(0, 0, width, height))
	fillImage(dst, color.White)

	for y := 0; y < modulesY; y++ {
		for x := 0; x < modulesX; x++ {
			if !isDark(code.At(bounds.Min.X+x, bounds.Min.Y+y)) {
				continue
			}
			startX := (x + clientQRQuietZoneModules) * modulePixels
			startY := (y + clientQRQuietZoneModules) * modulePixels
			for yy := 0; yy < modulePixels; yy++ {
				for xx := 0; xx < modulePixels; xx++ {
					dst.Set(startX+xx, startY+yy, color.Black)
				}
			}
		}
	}
	return dst
}

func fillImage(img *image.RGBA, c color.Color) {
	for y := img.Bounds().Min.Y; y < img.Bounds().Max.Y; y++ {
		for x := img.Bounds().Min.X; x < img.Bounds().Max.X; x++ {
			img.Set(x, y, c)
		}
	}
}

func isDark(c color.Color) bool {
	r, g, b, _ := c.RGBA()
	return r+g+b < 0xffff*3/2
}

func (w *web) clientImportKeyAPI(rw http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodPost || !w.validOrigin(r) {
		writeError(rw, http.StatusForbidden, "forbidden")
		return
	}
	key, client, err := w.service.ClientImportKey(id)
	if err != nil {
		writeClientExportError(rw, r)
		return
	}
	noStore(rw)
	writeJSON(rw, http.StatusOK, map[string]any{
		"client":     publicClient(client),
		"import_key": key,
		"format":     "vpn-conf-base64url",
		"warning":    "Experimental AmneziaVPN/DefaultVPN import key. Use .conf for production clients.",
	})
}

func writeClientExportError(rw http.ResponseWriter, r *http.Request) {
	http.NotFound(rw, r)
}

func (w *web) clientConfig(rw http.ResponseWriter, r *http.Request) {
	id := strings.TrimPrefix(r.URL.Path, "/clients/config/")
	conf, client, err := w.service.ClientConfigForDownload(id)
	if err != nil {
		http.NotFound(rw, r)
		return
	}
	noStore(rw)
	rw.Header().Set("Content-Type", "application/octet-stream")
	rw.Header().Set("Content-Disposition", `attachment; filename="`+configFilename(client)+`.conf"`)
	writeRawResponse(rw, []byte(conf))
}

func writeServerSentEvent(rw http.ResponseWriter, event string, body []byte) {
	// SSE frames carry JSON bytes only; callers marshal structured state or pass static JSON.
	_, _ = fmt.Fprintf(rw, "event: %s\ndata: %s\n\n", event, body) // nosemgrep: go.lang.security.audit.xss.no-fprintf-to-responsewriter.no-fprintf-to-responsewriter
}

func (w *web) publicState(ctx context.Context, state config.State) map[string]any {
	var tunnels []map[string]any
	firewallReport, firewallErr := w.service.FirewallCheck()
	state, runtime := w.service.ClientRuntimeSnapshot(state)
	traffic := w.clientTrafficSummary(ctx, state)
	statuses, _ := w.service.TunnelStatuses(state.Tunnels)
	for _, tunnel := range state.Tunnels {
		tunnels = append(tunnels, publicTunnelWithFirewall(tunnel, statuses[tunnel.ID], firewallSummaryForTunnel(tunnel, firewallReport, firewallErr), runtime[tunnel.ID], traffic[tunnel.ID]))
	}
	return map[string]any{
		"authenticated":       true,
		"apply_enabled":       w.cfg.ApplyConfig,
		"server_name":         state.ServerName,
		"server_host":         state.ServerHost,
		"warp":                w.service.WarpSummary(state),
		"database":            publicDatabase(w.cfg),
		"tls":                 publicTLS(w.tls.ReadStatus(), w.cfg),
		"build":               buildinfo.Current(),
		"published_udp_ports": w.cfg.PublishedUDPPorts,
		"profiles":            publicProfiles(state),
		"tunnels":             tunnels,
	}
}

func (w *web) clientTrafficSummary(ctx context.Context, state config.State) map[string]map[string]clientTrafficSummary {
	out := map[string]map[string]clientTrafficSummary{}
	for _, tunnel := range state.Tunnels {
		out[tunnel.ID] = map[string]clientTrafficSummary{}
	}
	if w.cfg.DatabaseMode != sqldb.ModeSQLite {
		return out
	}
	now := time.Now().UTC()
	rows, err := sqldb.ListTrafficSummary(ctx, w.cfg, now)
	if err != nil {
		return out
	}
	for _, tunnel := range state.Tunnels {
		for _, client := range tunnel.Clients {
			out[tunnel.ID][client.ID] = clientTrafficSummary{Enabled: true}
		}
	}
	for _, row := range rows {
		if _, ok := out[row.TunnelID]; !ok {
			out[row.TunnelID] = map[string]clientTrafficSummary{}
		}
		out[row.TunnelID][row.ClientID] = clientTrafficSummary{
			Enabled:         true,
			RxTotal:         row.RxTotal,
			TxTotal:         row.TxTotal,
			LimitBytes:      row.LimitBytes,
			LimitPeriod:     row.LimitPeriod,
			LimitUsageBytes: row.LimitUsageBytes,
			Exceeded:        trafficExceeded(row.LimitUsageBytes, row.LimitBytes),
		}
	}
	limits, err := sqldb.ListClientTrafficLimits(ctx, w.cfg)
	if err != nil {
		w.audit("warn", "traffic_history.limits_unavailable", "traffic limit summary unavailable", nil, err)
		return out
	}
	for _, limit := range limits {
		if _, ok := out[limit.TunnelID]; !ok {
			out[limit.TunnelID] = map[string]clientTrafficSummary{}
		}
		summary := out[limit.TunnelID][limit.ClientID]
		hasRecordedTraffic := summary.LimitBytes != nil
		summary.Enabled = true
		summary.LimitBytes = uint64Ptr(limit.LimitBytes)
		summary.LimitPeriod = limit.Period
		if !hasRecordedTraffic {
			summary.LimitUsageBytes = 0
		}
		summary.Exceeded = trafficExceeded(summary.LimitUsageBytes, summary.LimitBytes)
		out[limit.TunnelID][limit.ClientID] = summary
	}
	return out
}

func trafficExceeded(usageBytes uint64, limitBytes *uint64) bool {
	if limitBytes == nil {
		return false
	}
	return usageBytes >= *limitBytes
}

func (w *web) findClientForAPI(id string) (config.Tunnel, config.Client, bool) {
	state, err := w.service.State()
	if err != nil {
		return config.Tunnel{}, config.Client{}, false
	}
	for _, tunnel := range state.Tunnels {
		for _, client := range tunnel.Clients {
			if client.ID == id {
				return tunnel, client, true
			}
		}
	}
	return config.Tunnel{}, config.Client{}, false
}

func parseTrafficLimitBytes(raw json.RawMessage) (uint64, bool, error) {
	if len(raw) == 0 {
		return 0, false, errors.New("limit_bytes is required")
	}
	value := strings.TrimSpace(string(raw))
	if value == "null" {
		return 0, false, nil
	}
	parsed, err := strconv.ParseUint(value, 10, 64)
	if err != nil {
		return 0, false, errors.New("limit_bytes must be a positive integer or null")
	}
	if parsed == 0 {
		return 0, false, errors.New("limit_bytes must be positive")
	}
	return parsed, true, nil
}

func parseTrafficLimitPeriod(value string) (sqldb.TrafficLimitPeriod, error) {
	period := sqldb.TrafficLimitPeriod(strings.TrimSpace(value))
	if period == "" {
		return sqldb.TrafficLimitPeriodLifetime, nil
	}
	switch period {
	case sqldb.TrafficLimitPeriodLifetime, sqldb.TrafficLimitPeriodRolling30Days:
		return period, nil
	default:
		return "", errors.New("invalid traffic limit period")
	}
}

func uint64Ptr(value uint64) *uint64 {
	return &value
}

func publicDatabase(cfg config.Config) map[string]any {
	mode := cfg.DatabaseMode
	if mode == "" {
		mode = sqldb.ModeOff
	}
	return map[string]any{
		"mode":    mode,
		"enabled": mode != sqldb.ModeOff,
	}
}

func publicTLS(status webtls.Status, cfg config.Config) map[string]any {
	if status.Mode == "" {
		status.Mode = webtls.ModeOff
	}
	result := map[string]any{
		"mode":                  status.Mode,
		"valid":                 true,
		"trusted_proxy_headers": cfg.WebUITrustProxyHeaders,
		"trusted_proxy_cidrs":   len(cfg.WebUITrustedProxyCIDRs),
	}
	if status.Mode == webtls.ModeManual {
		result["subject"] = status.Subject
		result["issuer"] = status.Issuer
		result["not_before"] = status.NotBefore
		result["not_after"] = status.NotAfter
	}
	if status.Mode == webtls.ModeACMEDomain || status.Mode == webtls.ModeACMEIP {
		if status.Mode == webtls.ModeACMEDomain {
			result["domain"] = status.Domain
		} else {
			result["ip"] = status.IP
		}
		result["state"] = status.State
		if status.Error != "" {
			result["error"] = status.Error
		}
		if status.Warning != "" {
			result["warning"] = status.Warning
		}
		if !status.NextAttempt.IsZero() {
			result["next_attempt"] = status.NextAttempt
		}
		if status.State == "active" {
			result["subject"] = status.Subject
			result["issuer"] = status.Issuer
			result["not_before"] = status.NotBefore
			result["not_after"] = status.NotAfter
		}
		result["valid"] = status.Error == ""
	}
	return result
}

func (w *web) audit(level, event, message string, fields map[string]any, err error) {
	if w == nil || w.service == nil {
		return
	}
	w.service.Audit().Log(context.Background(), audit.Event{
		Level:   level,
		Event:   event,
		Message: message,
		Fields:  fields,
		Error:   audit.Error(err),
	})
	component := event
	if index := strings.IndexByte(component, '.'); index > 0 {
		component = component[:index]
	}
	runtimeLevel := slog.LevelInfo
	switch level {
	case "error":
		runtimeLevel = slog.LevelError
	case "warn":
		runtimeLevel = slog.LevelWarn
	}
	if strings.HasSuffix(event, ".viewed") {
		runtimeLevel = slog.LevelDebug
	}
	w.service.RuntimeLog().Log(context.Background(), runtimeLevel, component, event, message, runtimeAuditFields(fields), err)
}

func runtimeAuditFields(fields map[string]any) map[string]any {
	if len(fields) == 0 {
		return nil
	}
	allowed := map[string]struct{}{
		"automatic_port": {}, "client_id": {}, "clients": {}, "components": {}, "enabled": {},
		"egress": {}, "fail": {}, "limit_set": {}, "ok": {}, "port": {}, "profile": {},
		"results": {}, "traffic_limit_period": {}, "tunnel_id": {}, "tunnels": {}, "warn": {},
	}
	result := make(map[string]any)
	for key, value := range fields {
		if _, ok := allowed[key]; ok {
			result[key] = value
		}
	}
	return result
}

func doctorSummaryFields(results []doctor.Result) map[string]any {
	fields := map[string]any{"results": len(results)}
	okCount := 0
	warnCount := 0
	failCount := 0
	for _, result := range results {
		switch result.Level {
		case "ok":
			okCount++
		case "warn":
			warnCount++
		case "fail":
			failCount++
		}
	}
	fields["ok"] = okCount
	fields["warn"] = warnCount
	fields["fail"] = failCount
	return fields
}
