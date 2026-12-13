import { SiDiscord, SiSpotify, SiYoutubemusic } from 'react-icons/si';
import { MdOutlineExtension } from 'react-icons/md';
import { History, Sparkles } from 'lucide-react';
import { config } from '@/config';
import { PageHeader } from '@/components/PageHeader';
import { PrefetchLink } from '@/components/PrefetchLink';
import { useDiscord } from '@/extension/useDiscord';
import { useExtension } from '@/extension/useExtension';
import { useYtAuth } from '@/extension/useYtAuth';
import { useHistorySettings } from '@/playback/historyReporting';
import { useYoutubePremium } from '@/playback/youtube/premium';
import { useSignedIn } from '@/data/music/queries';
import { Glyph, LinkRow } from './SettingsPage';
import { CanvasToggle, DiscordIntegration, SpotifyIntegration, Toggle } from './IntegrationSettings';
import { settingsUi } from './settingsStyles';

function youtubeText(auth: ReturnType<typeof useYtAuth>): string {
  if (auth.state === 'checking') return 'Comprobando…';
  if (auth.state === 'unavailable') return 'Requiere la extensión';
  const { browserSignedIn, connected, active } = auth.auth;
  if (!browserSignedIn) return 'Sin sesión iniciada';
  if (!connected) return 'Desconectado';
  return active ? active.name : 'Sesión iniciada';
}

/** Account Management (AccountScreen on the phone): integrations and account-scoped toggles. */
export default function AccountSettingsPage() {
  const extension = useExtension();
  const yt = useYtAuth();
  const discord = useDiscord();
  const shareHistory = useHistorySettings((s) => s.share);
  const setShareHistory = useHistorySettings((s) => s.setShare);
  const present = extension.state === 'present';
  const signedIn = useSignedIn();
  const premiumAudio = useYoutubePremium((s) => s.enabled);
  const setPremiumAudio = useYoutubePremium((s) => s.setEnabled);
  const discordText =
    discord.state === 'ready' && discord.discord.connected
      ? discord.discord.enabled
        ? 'Activado'
        : 'Desactivado'
      : discord.state === 'ready' && discord.discord.available
        ? 'No conectado'
        : null;

  return (
    <div className={settingsUi.centered}>
      <PageHeader title="Cuenta e integraciones" back fallback="/settings" />
      <div className={settingsUi.body}>
        <section className={settingsUi.group}>
          <div className={settingsUi.integration}>
            <Glyph Icon={SiYoutubemusic} color="#ffffff" ink="#ff0033" />
            <span className={settingsUi.integrationName}>YouTube Music</span>
            <span className={settingsUi.value}>{youtubeText(yt)}</span>
          </div>
          <div className={settingsUi.integration}>
            <Glyph Icon={SiSpotify} color="#1ed760" />
            <span className={settingsUi.integrationName}>Spotify</span>
            {present ? <SpotifyIntegration /> : <span className={settingsUi.value}>Requiere la extensión</span>}
          </div>
          {present && discord.state === 'ready' && discord.discord.available && (
            <LinkRow to="/settings/discord" icon={<Glyph Icon={SiDiscord} color="#5865f2" />} title="Discord" value={discordText} />
          )}
          {!config.desktop && (
            <LinkRow
              to="/extension"
              icon={<Glyph Icon={MdOutlineExtension} color="#636366" />}
              title="Extensión DXMusic"
              value={present ? `v${extension.extension.info.version}` : 'No instalada'}
            />
          )}
        </section>
        <section className={`${settingsUi.group} mt-3 empty:hidden`}>
          <Toggle
            label="Compartir actividad de escucha en YouTube"
            detail={
              present && !extension.extension.info.capabilities.includes('yt.stats')
                ? 'Actualiza la extensión de BitChord para compartir: esta versión no puede enviar reproducciones a YouTube.'
                : 'Las canciones que reproduzcas aquí se guardan en tu historial de YouTube Music y mejoran sus recomendaciones.'
            }
            icon={<History size={18} />}
            checked={shareHistory}
            onChange={setShareHistory}
          />
          {/* With the account because it's a claim about the account: only a signed-in Premium session is offered the higher Opus rung. */}
          {signedIn && (
            <Toggle
              label="Audio de YouTube Premium"
              detail="Tengo Premium: reproduce Opus de ~256 kbps en lugar del estándar de 160 kbps. Se aplica desde la siguiente canción."
              icon={<Sparkles size={18} />}
              checked={premiumAudio}
              onChange={setPremiumAudio}
            />
          )}
          <CanvasToggle />
        </section>
      </div>
    </div>
  );
}
