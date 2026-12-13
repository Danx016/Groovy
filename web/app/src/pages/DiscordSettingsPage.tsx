import { config } from '@/config';
import { PageHeader } from '@/components/PageHeader';
import { useDiscord } from '@/extension/useDiscord';
import { DiscordIntegration, DiscordSettings } from './IntegrationSettings';
import { settingsUi } from './settingsStyles';

/** Discord rich presence (DiscordScreen on the phone): the account, then how the card reads. */
export default function DiscordSettingsPage() {
  const status = useDiscord();
  return (
    <div className={settingsUi.centered}>
      <PageHeader title="Discord" back fallback="/settings" />
      <div className={settingsUi.body}>
        <section className={settingsUi.group}>
          <div className={settingsUi.integrationPlain}>
            <span className={settingsUi.integrationName}>Cuenta</span>
            <DiscordIntegration />
          </div>
        </section>
        {status.state === 'ready' && !status.discord.connected && (
          <p className={settingsUi.footer}>
            {config.desktop
              ? 'Conectar abre discord.com en una ventana de BitChord y lee tu sesión ahí, una vez que hayas iniciado sesión.'
              : 'Conectar abre una página de la extensión que lee tu sesión de Discord desde una pestaña de discord.com. El reproductor web nunca la ve.'}{' '}
            Esto usa el token de tu propia cuenta, lo cual no está permitido por los términos de Discord.
          </p>
        )}
        {status.state === 'ready' && status.discord.connected && (
          <>
            <h2 className={settingsUi.sectionHeader}>Presencia</h2>
            <DiscordSettings />
          </>
        )}
      </div>
    </div>
  );
}
