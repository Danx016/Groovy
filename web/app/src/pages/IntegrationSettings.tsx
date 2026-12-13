import type { DiscordPresenceOptions } from '@bitchord/shared/bridge';
import { Clapperboard, Image, Sparkles } from 'lucide-react';
import type { ReactNode } from 'react';
import { APPLE_ORIGINS, useAppleAccess } from '@/data/apple/artistArt';
import { useAppleSettings } from '@/data/apple/motionArt';
import { useHostAccess } from '@/extension/useHostAccess';
import { LYRIC_EXTENSION_ORIGINS } from '@/lyrics/http';
import { useSpotifySettings } from '@/data/spotify/canvas';
import {
  useDiscord,
  useDiscordConnect,
  useDiscordDisconnect,
  useDiscordEnabled,
  useDiscordOptions,
  type DiscordStatus,
} from '@/extension/useDiscord';
import {
  openSpotifySignIn,
  useRefreshSpotifyAuth,
  useSetSpotifyConnected,
  useSpotifyAuth,
  type SpotifyAuthStatus,
} from '@/extension/useSpotifyAuth';
import { settingsUi } from './settingsStyles';
import { LiquidSwitch } from '@/components/LiquidSwitch';
import { Select } from '@/components/Select';

/** Allowed, or an Allow button that opens the extension's permission page. */
function HostAccessValue({ access, request }: ReturnType<typeof useHostAccess>) {
  const text = { checking: 'Comprobando…', unavailable: 'Requiere la extensión', granted: 'Permitido', needed: 'Sin permiso' }[access];
  return (
    <span className={settingsUi.value}>
      <span>{text}</span>
      {access === 'needed' && (
        <button className={settingsUi.inlineButton} onClick={request}>
          Permitir
        </button>
      )}
    </span>
  );
}

/** The Apple Music section's access row: one grant covers artist art and animated artwork. */
export function AppleMusicIntegration() {
  return <HostAccessValue {...useAppleAccess()} />;
}

/** The Apple Music section's switches. Neither needs an Apple Music account. */
export function AppleMusicToggles() {
  const { artistArt, motion, setArtistArt, setMotion } = useAppleSettings();
  return (
    <>
      <Toggle
        label="Arte de artista"
        detail="Las páginas de artistas usan la foto, el logotipo y el color de Apple Music."
        icon={<Image size={18} />}
        checked={artistArt}
        onChange={setArtistArt}
      />
      <Toggle
        label="Carátulas animadas"
        detail="Portadas en movimiento de Apple Music en el reproductor a pantalla completa y en páginas de álbumes. No se usan en conexiones medidas o con movimiento reducido."
        icon={<Sparkles size={18} />}
        checked={motion}
        onChange={setMotion}
      />
    </>
  );
}

/**
 * The lyric sources a page can't ask itself (KuGou, Genius…), as in the
 * Lyrics dialog. Apple's hosts are granted under Apple Music, so they aren't
 * asked for twice.
 */
const LYRIC_ONLY_ORIGINS = LYRIC_EXTENSION_ORIGINS.filter((o) => !APPLE_ORIGINS.includes(o));
export function LyricSourcesAccess() {
  return <HostAccessValue {...useHostAccess(LYRIC_ONLY_ORIGINS)} />;
}

/** The Spotify row's words and button (SpotifyLibraryScreen's states). */
export function SpotifyIntegration() {
  const auth = useSpotifyAuth();
  const connect = useSetSpotifyConnected();
  const retry = useRefreshSpotifyAuth();
  if (auth.state !== 'ready') return <span className={settingsUi.value}>{spotifyText(auth)}</span>;
  const { browserSignedIn, connected, signedIn } = auth.auth;
  const action = !browserSignedIn
    ? { label: 'Iniciar sesión', run: openSpotifySignIn }
    : !connected
      ? { label: 'Conectar', run: () => connect.mutate(true) }
      : !signedIn
        ? { label: 'Reintentar', run: () => retry.mutate() }
        : { label: 'Desconectar', run: () => connect.mutate(false) };
  return (
    <span className={settingsUi.value}>
      <span title={auth.auth.problem ?? undefined}>{spotifyText(auth)}</span>
      <button className={settingsUi.inlineButton} onClick={action.run} disabled={connect.isPending || retry.isPending}>
        {action.label}
      </button>
    </span>
  );
}

function spotifyText(auth: SpotifyAuthStatus): string {
  if (auth.state === 'checking') return 'Comprobando…';
  if (auth.state === 'unavailable') return 'Aún no disponible en esta versión';
  const { browserSignedIn, connected, signedIn, user } = auth.auth;
  if (!browserSignedIn) return 'Sin sesión iniciada en este navegador';
  if (!connected) return 'Desconectado';
  return signedIn ? `Sesión iniciada como ${user?.name ?? 'tu cuenta'}` : 'No se pudo leer tu cuenta';
}

export function DiscordIntegration() {
  const status = useDiscord();
  const connect = useDiscordConnect();
  const disconnect = useDiscordDisconnect();
  const text = discordText(status);
  if (status.state !== 'ready' || !status.discord.available) return <span className={settingsUi.value}>{text}</span>;
  const connected = status.discord.connected;
  return (
    <span className={settingsUi.value}>
      <span title={status.discord.problem ?? undefined}>{text}</span>
      <button
        className={settingsUi.inlineButton}
        onClick={() => (connected ? disconnect.mutate() : connect.mutate())}
        disabled={connect.isPending || disconnect.isPending}
      >
        {connected ? 'Desconectar' : 'Conectar'}
      </button>
    </span>
  );
}

function discordText(status: DiscordStatus): string {
  if (status.state === 'checking') return 'Comprobando…';
  if (status.state === 'unavailable') return 'No está en esta compilación de la extensión';
  const { available, connected, enabled, user, gateway, problem } = status.discord;
  if (!available) return 'No está en esta compilación de la extensión';
  if (!connected || !user) return 'No conectado';
  if (!enabled) return `${user.name} · presencia desactivada`;
  if (gateway === 'error') return problem ?? 'No se pudo conectar';
  if (gateway === 'ready') return `${user.name} · mostrando lo que escuchas`;
  if (gateway === 'connecting') return `${user.name} · conectando…`;
  return `${user.name} · activado`;
}

export function Toggle({
  label,
  detail,
  icon,
  checked,
  onChange,
  disabled = false,
}: {
  label: string;
  detail?: string;
  icon?: ReactNode;
  checked: boolean;
  onChange: (on: boolean) => void;
  disabled?: boolean;
}) {
  return (
    <label className={`${settingsUi.controlRow} ${disabled ? 'opacity-50' : ''}`}>
      {icon && (
        <span className={settingsUi.rowIcon} aria-hidden="true">
          {icon}
        </span>
      )}
      <span className={settingsUi.rowText}>
        <span>{label}</span>
        {detail && <span className={settingsUi.rowDetail}>{detail}</span>}
      </span>
      <LiquidSwitch checked={checked} disabled={disabled} onChange={onChange} />
    </label>
  );
}

/** Spotify Canvas behind the lyrics; only offered once signed in to Spotify. */
export function CanvasToggle() {
  const auth = useSpotifyAuth();
  const canvas = useSpotifySettings((s) => s.canvas);
  const setCanvas = useSpotifySettings((s) => s.setCanvas);
  if (auth.state !== 'ready' || !auth.auth.signedIn) return null;
  return (
    <Toggle
      label="Spotify Canvas"
      detail="El clip en bucle de Spotify detrás de las letras. No se usa en conexiones medidas o con movimiento reducido."
      icon={<Clapperboard size={18} />}
      checked={canvas}
      onChange={setCanvas}
    />
  );
}

const ACTIVITY_TYPES: { value: DiscordPresenceOptions['activityType']; label: string }[] = [
  { value: 'listening', label: 'Escuchando' },
  { value: 'playing', label: 'Jugando' },
  { value: 'watching', label: 'Viendo' },
  { value: 'competing', label: 'Compitiendo en' },
];

const STATUSES: { value: DiscordPresenceOptions['status']; label: string }[] = [
  { value: 'online', label: 'En línea' },
  { value: 'idle', label: 'Ausente' },
  { value: 'dnd', label: 'No molestar' },
  { value: 'invisible', label: 'Invisible' },
];

/** Discord presence (prompt §7.3): opt-in, with the one-line warning, then how the card reads. */
export function DiscordSettings() {
  const status = useDiscord();
  const setEnabled = useDiscordEnabled();
  const options = useDiscordOptions((s) => s.options);
  const set = useDiscordOptions((s) => s.set);
  if (status.state !== 'ready' || !status.discord.available || !status.discord.connected) return null;
  const on = status.discord.enabled;
  return (
    <>
      <section className={settingsUi.group}>
        <Toggle label="Mostrar lo que estás escuchando" checked={on} onChange={(v) => setEnabled.mutate(v)} />
        {on && (
          <>
            <label className={settingsUi.controlRow}>
              <span>Actividad</span>
              <Select
                label="Actividad"
                value={options.activityType}
                options={ACTIVITY_TYPES}
                onChange={(activityType) => set({ activityType })}
              />
            </label>
            <label className={settingsUi.controlRow}>
              <span>Nombre</span>
              <input
                className={settingsUi.input}
                placeholder="BitChord"
                value={options.activityName}
                onChange={(e) => set({ activityName: e.currentTarget.value })}
              />
            </label>
            <label className={settingsUi.controlRow}>
              <span>Estado</span>
              <Select label="Estado" value={options.status} options={STATUSES} onChange={(status) => set({ status })} />
            </label>
            <Toggle
              label="Destacar la canción"
              detail="Las listas de miembros muestran el título de la canción en lugar del artista."
              checked={options.useDetails}
              onChange={(v) => set({ useDetails: v })}
            />
            <Toggle label="Botón Escuchar" checked={options.button1Visible} onChange={(v) => set({ button1Visible: v })} />
            {options.button1Visible && (
              <label className={settingsUi.controlRow}>
                <span>Texto del botón Escuchar</span>
                <input
                  className={settingsUi.input}
                  placeholder="Escuchar en YouTube Music"
                  value={options.button1Text}
                  onChange={(e) => set({ button1Text: e.currentTarget.value })}
                />
              </label>
            )}
            <Toggle label="Botón BitChord" checked={options.button2Visible} onChange={(v) => set({ button2Visible: v })} />
            {options.button2Visible && (
              <label className={settingsUi.controlRow}>
                <span>Texto del botón BitChord</span>
                <input
                  className={settingsUi.input}
                  placeholder="Visitar BitChord"
                  value={options.button2Text}
                  onChange={(e) => set({ button2Text: e.currentTarget.value })}
                />
              </label>
            )}
          </>
        )}
      </section>
      <p className={settingsUi.footer}>
        Esto usa el token de tu propia cuenta de Discord, lo cual no está permitido por los términos de Discord. El texto del botón puede usar {'{song_name}'},{' '}
        {'{artist_name}'} y {'{album_name}'}.
      </p>
    </>
  );
}
