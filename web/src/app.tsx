import { PasswordInput, TextInput } from "@mantine/core";
import { AppProviders } from "./theme";
import { Button } from "./ui";
import * as api from "./api";
import { useI18n } from "./context";
import { actionErrorMessage, errorMessage } from "./errors";
import { ClientConfigPanel } from "./export-panel";
import { defaultCreateProfile } from "./form-values";
import { ClientSettingsForm, CreateClientForm, CreateTunnelForm, DeleteTunnelConfirmation, ProtocolForm, TunnelSettingsForm } from "./forms";
import { initialLocale, localeStorageKey, messages } from "./i18n";
import type { Locale } from "./i18n";
import { Icon } from "./icons";
import { ControllerPanel } from "./maintenance";
import { FleetWorkspace } from "./fleet";
import { navigate } from "./navigation";
import { ConfirmAction, Dialog, Empty, Toast } from "./shared";
import type { AppState, Tunnel } from "./types";
import type { LoadResult, Modal, RunAction, RunActionOptions } from "./ui-types";
import { profileTitle } from "./utils";
import { AllClients, Brand, ClientRow, FooterLinks, Shell, TunnelCard, TunnelFirstDashboard } from "./workspace";
import { TunnelRelays } from "./relays";
import type { ReactNode } from "react";
import { useCallback, useEffect, useRef, useState } from "react";

const themeKey = "awg-forge.theme";
const dashboardFilterKey = "awg-forge.dashboard-filter";

export function App() {
  const [state, setState] = useState<AppState | null>(null);
  const [authMode, setAuthMode] = useState<api.AuthMode>("standalone");
  const [selectedNode, setSelectedNode] = useState("");
  const [loggingOut, setLoggingOut] = useState(false);
  const [recoveryCodesPending, setRecoveryCodesPending] = useState(false);
  const [controllerOpen, setControllerOpen] = useState(false);
  const [authChecked, setAuthChecked] = useState(false);
  const [confirmation, setConfirmation] = useState<{ title: string; description: string; submit: string; action: () => Promise<void>; danger?: boolean } | null>(null);
  const [modal, setModal] = useState<Modal | null>(null);
  const [toast, setToast] = useState("");
  const [theme, setTheme] = useState(initialTheme);
  const [locale, setLocale] = useState<Locale>(initialLocale);
  const [clientTunnelFilter, setClientTunnelFilter] = useState("all");
  const [dashboardFilter, setDashboardFilterValue] = useState(localStorage.getItem(dashboardFilterKey) || "all");
  const [requestedTunnelID, setRequestedTunnelID] = useState<string | null>(null);
  const selectionVersion = useRef(0);
  const liveUpdatesEnabled = state !== null;
  const m = messages[locale];
  const messagesRef = useRef(m);
  const authenticatedRef = useRef(false);
  const authGenerationRef = useRef(0);
  const logoutPendingRef = useRef(false);
  const selectionGenerationRef = useRef(0);
  const controllerActivationPendingRef = useRef(false);
  messagesRef.current = m;

  const clearSession = useCallback(() => {
    authGenerationRef.current += 1;
    selectionGenerationRef.current += 1;
    authenticatedRef.current = false;
    setSelectedNode("");
    setModal(null);
    setConfirmation(null);
    setControllerOpen(false);
    setRecoveryCodesPending(false);
    setState(null);
  }, []);

  const load = useCallback(async (options: { quiet?: boolean } = {}): Promise<LoadResult> => {
    const generation = authGenerationRef.current;
    const current = () => generation === authGenerationRef.current && !controllerActivationPendingRef.current && !logoutPendingRef.current;
    if (!current()) return "failed";
    try {
      const auth = await api.authStatus();
      if (!current()) return "failed";
      setAuthMode(auth.mode);
      if (auth.mode === "activating") {
        setAuthChecked(true);
        return "failed";
      }
      const next = await api.state();
      if (!current()) return "failed";
      authenticatedRef.current = true;
      setState(next);
      setAuthChecked(true);
      return "ok";
    } catch (err) {
      if (!current()) return "failed";
      setAuthChecked(true);
      if (err instanceof api.APIError && err.status === 401) {
        const wasAuthenticated = authenticatedRef.current;
        clearSession();
        if (wasAuthenticated) notify(messagesRef.current.common.sessionExpired);
        return "unauthorized";
      }
      if (!options.quiet) notify(errorMessage(err, messagesRef.current.common.requestFailed));
      return "failed";
    }
  }, [clearSession]);

  async function logoutSession() {
    logoutPendingRef.current = true;
    setLoggingOut(true);
    clearSession();
    try { await api.logout(); } catch { /* Local session was cleared first. */ }
    finally { logoutPendingRef.current = false; setLoggingOut(false); }
  }

  function selectNode(nodeID: string) {
    selectionGenerationRef.current += 1;
    setModal(null);
    setConfirmation(null);
    setSelectedNode(nodeID);
  }

  function setControllerActivationPending(pending: boolean) {
    setSelectedNode("");
    controllerActivationPendingRef.current = pending;
    authGenerationRef.current += 1;
  }

  useEffect(() => {
    document.documentElement.dataset.theme = theme;
    localStorage.setItem(themeKey, theme);
  }, [theme]);

  useEffect(() => {
    document.documentElement.lang = locale;
    localStorage.setItem(localeStorageKey, locale);
  }, [locale]);

  useEffect(() => {
    void load();
  }, [load]);

  useEffect(() => {
    if (!authChecked || liveUpdatesEnabled || loggingOut) return;
    let disposed = false;
    let timer: ReturnType<typeof setTimeout>;
    const generation = authGenerationRef.current;
    async function observeAuthMode() {
      try {
        const status = await api.authStatus();
        if (!disposed && generation === authGenerationRef.current) setAuthMode(status.mode);
      } catch {
        // Keep the login mode while the auth endpoint is temporarily unavailable.
      } finally {
        if (!disposed) timer = setTimeout(observeAuthMode, 2000);
      }
    }
    timer = setTimeout(observeAuthMode, 2000);
    return () => { disposed = true; clearTimeout(timer); };
  }, [authChecked, liveUpdatesEnabled, loggingOut]);

  useEffect(() => {
    if (!liveUpdatesEnabled) return undefined;
    let fallback: ReturnType<typeof globalThis.setInterval> | null = null;
    const events = new EventSource("/api/events");
    const generation = authGenerationRef.current;
    events.addEventListener("state", (event) => {
      if (generation !== authGenerationRef.current || !authenticatedRef.current) return;
      try {
        setState(JSON.parse((event as MessageEvent).data) as AppState);
      } catch {
        notify(messagesRef.current.events.liveUpdateFailed);
      }
    });
    events.onerror = () => {
      events.close();
      if (generation !== authGenerationRef.current || !authenticatedRef.current) return;
      void load({ quiet: true });
      fallback = globalThis.setInterval(() => void load({ quiet: true }), 5000);
    };
    const authCheck = globalThis.setInterval(() => void load({ quiet: true }), 60000);
    return () => {
      events.close();
      if (fallback) globalThis.clearInterval(fallback);
      globalThis.clearInterval(authCheck);
    };
  }, [authMode, liveUpdatesEnabled, load]);

  const profiles = state?.profiles || [];
  const active = defaultCreateProfile(profiles);
  const allTunnels = state?.tunnels || [];

  function setDashboardFilter(filter: string) {
    localStorage.setItem(dashboardFilterKey, filter);
    setDashboardFilterValue(filter);
  }

  function beginTunnelCreate() {
    const version = ++selectionVersion.current;
    setRequestedTunnelID(null);
    return (tunnelID: string) => {
      if (version !== selectionVersion.current) return false;
      localStorage.setItem("awg-forge.selected-tunnel", tunnelID);
      setRequestedTunnelID(tunnelID);
      return true;
    };
  }

  function selectTunnelExplicitly() {
    selectionVersion.current += 1;
    setRequestedTunnelID(null);
  }

  function notify(message: string) {
    setToast(message);
    globalThis.setTimeout(() => setToast((current) => (current === message ? "" : current)), 3600);
  }

  async function runAction<T>(label: string, fn: () => Promise<T>, options: RunActionOptions<T> = {}) {
    const generation = authGenerationRef.current;
    const selection = selectionGenerationRef.current;
    const current = () => generation === authGenerationRef.current && selection === selectionGenerationRef.current && !logoutPendingRef.current;
    const closeOriginatingModal = () => setModal((current) => current === modal ? null : current);
    try {
      const result = await fn();
      if (!current()) return;
      options.onSuccess?.(result);
      if (options.close !== false) closeOriginatingModal();
      if (options.reload !== false) await load({ quiet: true });
      if (current()) notify(label);
    } catch (err) {
      if (!current()) return;
      if (options.errorMode === "inline") throw err;
      const message = actionErrorMessage(err, m);
      if (message.includes("apply failed")) {
        closeOriginatingModal();
        await load({ quiet: true });
      }
      notify(message);
    }
  }

  const renderScope = authMode === "controller"
    ? (workspace: ReactNode) => <FleetWorkspace key={authGenerationRef.current} selected={selectedNode} select={selectNode} unauthorized={clearSession} m={m}>{workspace}</FleetWorkspace>
    : undefined;
  const controllerDialog = state && controllerOpen && (
    <Dialog title={m.maintenance.tabs.controller} onClose={() => {
      if (controllerActivationPendingRef.current || recoveryCodesPending) {
        notify(m.controller.codesNote);
        return;
      }
      setControllerOpen(false);
    }}>
      <ControllerPanel
        state={state}
        notify={notify}
        reload={async () => { await load({ quiet: true }); }}
        close={() => setControllerOpen(false)}
        setRecoveryCodesPending={setRecoveryCodesPending}
        setControllerActivationPending={setControllerActivationPending}
      />
      <Toast message={toast} />
    </Dialog>
  );

  const i18n = { locale, setLocale, m };
  const shellProps = { theme, setTheme, locale, setLocale, resetTunnelFilter: () => setDashboardFilter("all"), notify, reload: async () => { await load({ quiet: true }); } };

  if (!authChecked) return <AppProviders i18n={i18n} theme={theme}><Splash /></AppProviders>;
  if (!state) {
    return (
      <AppProviders i18n={i18n} theme={theme}>
        <Login suspended={loggingOut} mode={authMode} onLogin={() => { authGenerationRef.current += 1; setSelectedNode(""); return load(); }} {...shellProps} />
        <Toast message={toast} />
      </AppProviders>
    );
  }
  if (!active) return <AppProviders i18n={i18n} theme={theme}><Shell state={state} {...shellProps} logout={() => void logoutSession()} openController={() => setControllerOpen(true)} renderScope={renderScope} remote={Boolean(selectedNode)} overlays={controllerDialog}><Empty title={m.dashboard.noProfiles} text={m.dashboard.noProfilesText} /></Shell></AppProviders>;

  const requestRegeneration = (tunnel: Tunnel) => setConfirmation({
    title: m.forms.regenerate,
    description: `${tunnel.name} · ${profileTitle(tunnel.profile)}. ${m.forms.regenerateConfirm} ${m.ui.regenerateDetail} ${tunnel.profile === "awg_3" ? m.ui.awg3RegenerateDetail : ""}`,
    submit: m.forms.regenerate,
    action: () => runAction(m.forms.protocolRegenerated, () => api.regenerateProtocol(tunnel.id, tunnel.profile), { errorMode: "inline" }),
  });

  const renderTunnel = (tunnel: Tunnel) => (
    <TunnelCard
      key={tunnel.id}
      tunnel={tunnel}
      onCreateClient={() => setModal({ kind: "create-client", tunnelID: tunnel.id })}
      onSettings={() => setModal({ kind: "settings", tunnel })}
      onProtocol={() => setModal({ kind: "protocol", tunnel })}
      renderSettings={() => <TunnelSettingsForm key={`${tunnel.id}:${tunnel.revision}`} state={state} tunnel={tunnel} runAction={runAction} />}
      renderProtocol={() => <ProtocolForm key={`${tunnel.id}:${tunnel.revision}`} tunnel={tunnel} runAction={runAction} onRegenerate={() => requestRegeneration(tunnel)} />}
      renderRelays={() => <TunnelRelays key={tunnel.id} tunnel={tunnel} serverHost={state.server_host} runAction={runAction} />}
      onRegenerate={() => requestRegeneration(tunnel)}
      onRestart={() => runAction(m.actions.tunnelRestarted, () => api.restartTunnel(tunnel.id))}
      onDelete={() => {
        if (tunnel.clients.some((client) => client.ever_connected)) {
          setModal({ kind: "delete-tunnel", tunnel });
          return;
        }
        setConfirmation({ title: m.actions.deleteTunnelTitle, description: m.actions.deleteTunnelConfirm(tunnel.name), submit: m.common.delete, danger: true, action: () => runAction(m.actions.tunnelDeleted, () => api.deleteTunnel(tunnel.id), { errorMode: "inline" }) });
      }}
      onClientConfig={(client) => setModal({ kind: "client-config", client })}
      onClientSettings={(client) => setModal({ kind: "client-settings", tunnel, client })}
      onClientToggle={(client) => {
        if (!client.enabled && client.traffic?.exceeded) {
          notify(m.forms.trafficLimitEnableBlocked);
          return;
        }
        void runAction(client.enabled ? m.actions.clientDisabled : m.actions.clientEnabled, () => api.setClientEnabled(client.id, !client.enabled));
      }}
      onClientDelete={(client) => setConfirmation({ title: m.common.delete, description: m.actions.deleteClientConfirm(client.name, tunnel.name, client.address), submit: m.common.delete, danger: true, action: () => runAction(m.actions.clientDeleted, () => api.deleteClient(client.id), { errorMode: "inline" }) })}
    />
  );

  const overlays = <>
    {controllerDialog}
    {modal && <Dialog title={modalTitle(modal, m)} wide={modal.kind === "protocol" || modal.kind === "client-config"} onClose={() => setModal(null)}><ModalContent onTunnelCreateStarted={beginTunnelCreate} onClientCreated={(tunnelID) => {
      if (modal.kind === "create-client" && modal.origin === "global") {
        if (clientTunnelFilter !== "all") setClientTunnelFilter(tunnelID);
        navigate("clients");
      }
    }} onRegenerate={requestRegeneration} modal={modal} state={state} notify={notify} close={() => setModal(null)} runAction={runAction} /><Toast message={toast} /></Dialog>}
    {confirmation && <ConfirmAction title={confirmation.title} description={confirmation.description} submit={confirmation.submit} danger={confirmation.danger} onClose={() => setConfirmation(null)} onConfirm={confirmation.action} />}
    {!modal && !controllerOpen && <Toast message={toast} />}
  </>;
  const renderClient = (client: import("./types").Client, tunnel: Tunnel) => <ClientRow key={client.id} client={client} tunnel={tunnel} withTunnel
    onConfig={() => setModal({ kind: "client-config", client })}
    onSettings={() => setModal({ kind: "client-settings", client, tunnel })}
    onToggle={() => { if (!client.enabled && client.traffic?.exceeded) { notify(m.forms.trafficLimitEnableBlocked); return; } void runAction(client.enabled ? m.actions.clientDisabled : m.actions.clientEnabled, () => api.setClientEnabled(client.id, !client.enabled)); }}
    onDelete={() => setConfirmation({ title: m.common.delete, description: m.actions.deleteClientConfirm(client.name, tunnel.name, client.address), submit: m.common.delete, danger: true, action: () => runAction(m.actions.clientDeleted, () => api.deleteClient(client.id), { errorMode: "inline" }) })}
  />;
  const onCreateClient = (tunnel?: Tunnel) => setModal({ kind: "create-client", tunnelID: tunnel?.id, origin: "global" });
  const renderClients = () => <AllClients onCreateTunnel={() => setModal({ kind: "create-tunnel", profile: active })} state={state} tunnelFilter={clientTunnelFilter} setTunnelFilter={setClientTunnelFilter} renderClient={renderClient} onCreateClient={onCreateClient} />;
  return (
    <AppProviders i18n={i18n} theme={theme}>
    <Shell onCreateTunnel={() => setModal({ kind: "create-tunnel", profile: active })} onCreateClient={onCreateClient} onExplicitTunnelSelected={selectTunnelExplicitly} renderClient={renderClient} overlays={overlays} renderClients={renderClients} state={state} {...shellProps} logout={() => void logoutSession()} openController={() => setControllerOpen(true)} renderScope={renderScope} remote={Boolean(selectedNode)}>
      <TunnelFirstDashboard
        profiles={profiles}
        tunnels={allTunnels}
        filter={dashboardFilter}
        setFilter={setDashboardFilter}
        requestedTunnelID={requestedTunnelID}
        onRequestedTunnelOpened={() => setRequestedTunnelID(null)}
        onExplicitTunnelSelected={selectTunnelExplicitly}
        onCreateTunnel={(profile) => setModal({ kind: "create-tunnel", profile: profile || active })}
        renderTunnel={renderTunnel}
      />
    </Shell>
    </AppProviders>
  );
}

function Login({ suspended, mode, onLogin, theme, setTheme, locale, setLocale }: { suspended: boolean; mode: api.AuthMode; onLogin: () => Promise<LoadResult>; notify: (message: string) => void; theme: string; setTheme: (theme: string) => void; locale: Locale; setLocale: (locale: Locale) => void }) {
  const { m } = useI18n();
  const [username, setUsername] = useState("");
  const [password, setPassword] = useState("");
  const [code, setCode] = useState("");
  const [recovery, setRecovery] = useState(false);
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const [secureCookieRejected, setSecureCookieRejected] = useState(false);
  const usernameLabel = mode === "controller" ? m.controller.username : m.ui.username;
  const documentationURL = `https://github.com/astronaut808/awg-forge/blob/master/docs/${locale}/configuration.md`;
  return (
    <main className="login-shell">
      <div className="login-stack">
        <section className="panel login-card">
          <Brand />
          <div className="login-heading"><h1>{m.ui.loginTitle}</h1><p>{m.ui.loginSubtitle}</p></div>
          <form
            className="form single"
            onSubmit={async (event) => {
              event.preventDefault();
              if (suspended || mode === "activating") return;
              setBusy(true);
              setSecureCookieRejected(false);
              setError("");
              try {
                if (mode === "controller") await api.controllerLogin(username, password, code, recovery);
                else await api.login(username, password);
                if (await onLogin() === "unauthorized") setSecureCookieRejected(true);
              } catch (err) {
                setError(err instanceof api.APIError && err.status === 401 ? m.ui.invalidCredentials : errorMessage(err, m.common.requestFailed));
              } finally {
                setBusy(false);
              }
            }}
          >
            <TextInput className="form-control" label={usernameLabel} aria-label={usernameLabel} name="username" autoComplete="username" autoCapitalize="none" spellCheck={false} required value={username} onChange={(event) => setUsername(event.currentTarget.value)} />
            <PasswordInput visibilityToggleButtonProps={{ "aria-label": m.ui.togglePassword }} className="form-control" label={mode === "controller" ? m.controller.password : m.login.password} aria-label={mode === "controller" ? m.controller.password : m.login.password} required autoComplete="current-password" value={password} onChange={(event) => setPassword(event.currentTarget.value)} />
            {mode === "controller" && <><TextInput className="form-control" label={recovery ? m.controller.recoveryCode : m.controller.code} aria-label={recovery ? m.controller.recoveryCode : m.controller.code} autoComplete="one-time-code" required value={code} onChange={(event) => setCode(event.currentTarget.value)} /><Button className="button" type="button" onClick={() => { setRecovery(!recovery); setCode(""); }}>{recovery ? m.controller.useAuthenticator : m.controller.useRecovery}</Button></>}
            {mode === "activating" && <p role="status">{m.controller.unavailable}</p>}
            <Button className="button primary wide" disabled={busy || suspended || mode === "activating"} type="submit">{busy ? m.login.loggingIn : m.login.logIn}</Button>
            {error && <p className="form-error" role="alert">{error}</p>}
            {secureCookieRejected && (
              <div className="notice login-notice" role="alert">
                <p>{m.login.secureCookieRejected}</p>
                <p>{m.login.secureCookieHTTPS}</p>
                <p>{m.login.secureCookieHTTP} <code>SESSION_COOKIE_SECURE=false</code></p>
                <a href={documentationURL} target="_blank" rel="noreferrer">{m.common.docs}</a>
              </div>
            )}
          </form>
        </section>
        <FooterLinks
          extra={(
            <>
              <Button className="footer-link icon" type="button" title={m.aria.toggleTheme} aria-label={m.aria.toggleTheme} onClick={() => setTheme(theme === "dark" ? "light" : "dark")}>
                <Icon name={theme === "dark" ? "sun" : "moon"} />
              </Button>
              <Button className="footer-link" type="button" title={m.aria.toggleLanguage} aria-label={m.aria.toggleLanguage} onClick={() => setLocale(locale === "en" ? "ru" : "en")}>
                {locale === "en" ? "RU" : "EN"}
              </Button>
            </>
          )}
        />
      </div>
    </main>
  );
}

function ModalContent({ modal, state, notify, close, runAction, onRegenerate, onTunnelCreateStarted, onClientCreated }: {
  modal: Modal;
  onRegenerate: (tunnel: Tunnel) => void;
  onTunnelCreateStarted: () => (tunnelID: string) => boolean;
  onClientCreated: (tunnelID: string) => void;
  state: AppState;
  notify: (message: string) => void;
  close: () => void;
  runAction: RunAction;
}) {
  if (modal.kind === "create-tunnel") return <CreateTunnelForm state={state} profile={modal.profile} runAction={runAction} onCreateStarted={onTunnelCreateStarted} />;
  if (modal.kind === "settings") return <TunnelSettingsForm state={state} tunnel={modal.tunnel} runAction={runAction} />;
  if (modal.kind === "protocol") return <ProtocolForm tunnel={modal.tunnel} runAction={runAction} onRegenerate={() => onRegenerate(modal.tunnel)} />;
  if (modal.kind === "create-client") return <CreateClientForm tunnels={state.tunnels} initialTunnelID={modal.tunnelID} onCreated={onClientCreated} trafficLimitsEnabled={state.database.enabled} runAction={runAction} />;
  if (modal.kind === "client-settings") {
    const tunnel = state.tunnels.find((item) => item.id === modal.tunnel.id) ?? modal.tunnel;
    return <ClientSettingsForm client={modal.client} tunnel={tunnel} runAction={runAction} />;
  }
  if (modal.kind === "client-config") {
    const tunnel = state.tunnels.find((item) => item.id === modal.client.tunnel_id);
    const client = tunnel?.clients.find((item) => item.id === modal.client.id) ?? modal.client;
    const relay = tunnel?.relays?.find((item) => item.id === client.relay_id);
    const exportKey = JSON.stringify([client.id, tunnel?.revision, relay?.host, relay?.port]);
    return <ClientConfigPanel key={exportKey} client={client} notify={notify} />;
  }
  return <DeleteTunnelConfirmation tunnel={modal.tunnel} close={close} runAction={runAction} />;
}

function Splash() {
  const { m } = useI18n();
  return <main className="login-shell"><section className="panel login-card"><Brand /><p>{m.login.loading}</p></section></main>;
}

function initialTheme(): string {
  const stored = localStorage.getItem(themeKey);
  if (stored === "light" || stored === "dark") return stored;
  return globalThis.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
}

function modalTitle(modal: Modal, m: (typeof messages)["en"]): string {
  switch (modal.kind) {
    case "create-tunnel": return m.forms.createTunnelTitle;
    case "settings": return m.forms.tunnelSettingsTitle;
    case "protocol": return m.forms.protocolTitle;
    case "create-client": return m.forms.createClientTitle;
    case "client-settings": return m.forms.clientSettingsTitle;
    case "client-config": return m.clientConfig.title;
    case "delete-tunnel": return m.actions.deleteTunnelTitle;
  }
}
