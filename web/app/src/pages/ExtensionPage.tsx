import { ChevronRight } from 'lucide-react';
import { useState, type ComponentType } from 'react';
import { FaChrome, FaFirefoxBrowser } from 'react-icons/fa';
import { SiDiscord, SiSpotify, SiYoutubemusic } from 'react-icons/si';
import type { Capability } from '@bitchord/shared/bridge';
import { PageHeader } from '@/components/PageHeader';
import { config } from '@/config';
import { useExtension, type ExtensionStatus } from '@/extension/useExtension';
import { downloadUrl, useExtensionUpdate, usePublishedExtension, type PublishedExtension } from '@/extension/useExtensionUpdate';
import { useYtAuth, type YtAuthStatus } from '@/extension/useYtAuth';
import { PrefetchLink } from '@/components/PrefetchLink';
import { DiscordIntegration, SpotifyIntegration } from './IntegrationSettings';
import { settingsUi } from './settingsStyles';

type Browser = 'chrome' | 'firefox';

interface Download {
  browser: Browser;
  title: string;
  detail: string;
  href: string;
  Icon: ComponentType<{ size?: number; className?: string }>;
  steps: string[];
  updateSteps: string[];
}

/**
 * The two builds, as published (extension.json): the zip and the folder in it
 * carry the version, "bitchord-extension-chrome (0.4.3)". Before that file
 * has loaded, the configured URLs and the unversioned names stand in.
 */
function downloadsFor(published: PublishedExtension | null): Download[] {
  const folder = (browser: Browser) => `bitchord-extension-${browser}${published ? ` (${published.version})` : ''}`;
  return [
    {
      browser: 'chrome',
      title: 'Descargar para Chrome',
      detail: 'Chrome, Edge, Brave y otros navegadores basados en Chromium',
      href: published ? downloadUrl(published.files.chrome) : config.extensionChromeUrl,
      Icon: FaChrome,
      steps: [
        `Extrae el zip en un lugar donde lo conserves. Contiene una carpeta, ${folder('chrome')}.`,
        'Abre chrome://extensions y activa el Modo de desarrollador.',
        'Elige Cargar descomprimida y selecciona esa carpeta.',
        'Vuelve a esta página: el estado de arriba cambiará a Instalada.',
      ],
      updateSteps: [
        `Extrae el nuevo zip. Contiene ${folder('chrome')}.`,
        'En chrome://extensions, elige Cargar descomprimida y selecciona esa carpeta. Tiene el mismo ID, así que reemplaza a la anterior y conserva tus ajustes.',
        'Elimina la carpeta antigua y vuelve a esta página: la versión de arriba se actualiza sola.',
      ],
    },
    {
      browser: 'firefox',
      title: 'Descargar para Firefox',
      detail: 'Firefox 128 o superior',
      href: published ? downloadUrl(published.files.firefox) : config.extensionFirefoxUrl,
      Icon: FaFirefoxBrowser,
      steps: [
        `Extrae el zip. Contiene una carpeta, ${folder('firefox')}.`,
        'Abre about:debugging#/runtime/this-firefox y elige Cargar complemento temporal.',
        'Selecciona manifest.json dentro de esa carpeta.',
        'Firefox elimina los complementos temporales al cerrarse; pronto habrá una versión firmada.',
      ],
      updateSteps: [
        `Extrae el nuevo zip. Contiene ${folder('firefox')}.`,
        'En about:debugging, elige Cargar complemento temporal y selecciona manifest.json en la nueva carpeta.',
        'Vuelve a esta página: la versión de arriba se actualiza sola.',
      ],
    },
  ];
}

/** The browser this page is open in, to put its download first. */
const currentBrowser: Browser = /firefox/i.test(navigator.userAgent) ? 'firefox' : 'chrome';

interface Integration {
  name: string;
  Icon: ComponentType<{ size?: number; className?: string }>;
  color: string;
  capability: Capability;
  /** What the row says when the extension serves this integration. */
  ready: string;
}

const INTEGRATIONS: Integration[] = [
  { name: 'YouTube Music', Icon: SiYoutubemusic, color: '#ff0033', capability: 'yt', ready: 'Reproducción lista · sin sesión iniciada' },
  { name: 'Spotify', Icon: SiSpotify, color: '#1ed760', capability: 'spotify', ready: 'No conectado' },
  { name: 'Discord', Icon: SiDiscord, color: '#5865f2', capability: 'discord', ready: 'Desactivado' },
];

/** YouTube Music's row: who requests act as, once the extension reports it. */
function youtubeStatus(auth: YtAuthStatus): string | null {
  if (auth.state !== 'ready') return null;
  const { browserSignedIn, connected, active } = auth.auth;
  if (!browserSignedIn) return 'Reproducción lista · sin sesión iniciada';
  if (!connected) return 'Desconectado';
  return active ? `Sesión iniciada como ${active.name}` : 'Sesión iniciada · no se pudo leer la cuenta';
}

/** One integration's state, honest about what this extension version can do. */
function integrationStatus(status: ExtensionStatus, integration: Integration, auth: YtAuthStatus): string {
  if (status.state === 'checking') return 'Comprobando…';
  if (status.state === 'missing') return 'Requiere la extensión';
  if (!status.extension.info.capabilities.includes(integration.capability)) return 'Aún no disponible en esta versión';
  return (integration.capability === 'yt' && youtubeStatus(auth)) || integration.ready;
}

export default function ExtensionPage() {
  const status = useExtension();
  const update = useExtensionUpdate();
  const DOWNLOADS = downloadsFor(usePublishedExtension());
  const auth = useYtAuth();
  const [chosen, setChosen] = useState<Browser | null>(null);
  const [updating, setUpdating] = useState(false);
  const downloads = [...DOWNLOADS].sort((a, b) => Number(b.browser === currentBrowser) - Number(a.browser === currentBrowser));
  const installedBrowser: Browser | null =
    status.state === 'present' ? (status.extension.info.browser === 'firefox' ? 'firefox' : 'chrome') : null;
  const forUpdate = DOWNLOADS.find((d) => d.browser === (installedBrowser ?? currentBrowser))!;
  const steps = DOWNLOADS.find((d) => d.browser === chosen)?.steps;

  return (
    <div className={settingsUi.centered}>
      <PageHeader title="Extensión DXMusic" back fallback="/settings" />
      <div className={settingsUi.body}>
        <section className={settingsUi.group} aria-live="polite">
          <div className={settingsUi.row}>
            <span>Estado</span>
            <span className={settingsUi.value}>
              {status.state === 'checking' && 'Comprobando…'}
              {status.state === 'missing' && 'No instalada'}
              {status.state === 'present' && (
                <>
                  <span className={settingsUi.dot} aria-hidden="true" />
                  Instalada · v{status.extension.info.version}
                </>
              )}
            </span>
          </div>
          {update.state !== 'unknown' && (
            <div className={settingsUi.row}>
              <span>Última</span>
              <span className={settingsUi.value}>
                v{update.latest.version}
                {update.state === 'current' && ' · Actualizada'}
              </span>
            </div>
          )}
          {status.state === 'present' && (
            <div className={settingsUi.row}>
              <span>Conexión</span>
              <span className={settingsUi.value}>
                {status.extension.bridge.transport === 'external' ? 'Directa' : 'Retransmisión de página'} ·{' '}
                {status.extension.info.browser === 'firefox' ? 'Firefox' : 'Chromium'}
              </span>
            </div>
          )}
        </section>
        {update.state === 'available' && (
          <>
            <a
              className={`${settingsUi.group} ${settingsUi.download} mt-3`}
              href={forUpdate.href}
              download
              onClick={() => setUpdating(true)}
            >
              <span className={settingsUi.updateDot} aria-hidden="true" />
              <span className={settingsUi.downloadText}>
                <span className={settingsUi.downloadTitle}>Actualizar a v{update.latest.version}</span>
                <span className={settingsUi.downloadDetail}>
                  Tienes v{update.installed}. Descarga la nueva compilación para {forUpdate.browser === 'firefox' ? 'Firefox' : 'Chrome'}{' '}
                  y luego recarga la extensión.
                </span>
              </span>
              <ChevronRight size={16} strokeWidth={2.4} className={settingsUi.chevron} />
            </a>
            {updating && (
              <ol className={settingsUi.steps}>
                {forUpdate.updateSteps.map((step) => (
                  <li key={step}>{step}</li>
                ))}
              </ol>
            )}
          </>
        )}
        <p className={settingsUi.footer}>
          La extensión realiza el trabajo de red e inicio de sesión que una página web no tiene permitido hacer. Los complementos y la mayoría de
          proveedores de letras funcionan sin ella.
        </p>

        <h2 className={settingsUi.sectionHeader}>Obtener la extensión</h2>
        <section className={settingsUi.group}>
          {downloads.map(({ browser, title, detail, href, Icon }) => (
            <a
              key={browser}
              className={settingsUi.download}
              href={href}
              download
              onClick={() => setChosen(browser)}
            >
              <Icon size={28} className="text-primary" />
              <span className={settingsUi.downloadText}>
                <span className={settingsUi.downloadTitle}>{title}</span>
                <span className={settingsUi.downloadDetail}>
                  {detail}
                  {browser === currentBrowser && ' · Este navegador'}
                </span>
              </span>
              <ChevronRight size={16} strokeWidth={2.4} className={settingsUi.chevron} />
            </a>
          ))}
        </section>
        {steps ? (
          <ol className={settingsUi.steps}>
            {steps.map((step) => (
              <li key={step}>{step}</li>
            ))}
          </ol>
        ) : (
          <p className={settingsUi.footer}>Elige tu navegador para descargar la extensión y ver cómo instalarla.</p>
        )}

        <h2 className={settingsUi.sectionHeader}>Integraciones</h2>
        <section className={settingsUi.group}>
          {INTEGRATIONS.map((integration) => (
            <div key={integration.name} className={settingsUi.integration}>
              <span className={settingsUi.integrationIcon} style={{ backgroundColor: integration.color }}>
                <integration.Icon size={15} />
              </span>
              <span className={settingsUi.integrationName}>{integration.name}</span>
              {status.state === 'present' && integration.capability === 'spotify' ? (
                <SpotifyIntegration />
              ) : status.state === 'present' && integration.capability === 'discord' ? (
                <DiscordIntegration />
              ) : (
                <span className={settingsUi.value}>{integrationStatus(status, integration, auth)}</span>
              )}
            </div>
          ))}
        </section>
        {auth.state === 'ready' && auth.auth.problem && (
          <p className={settingsUi.footer}>YouTube Music: {auth.auth.problem}.</p>
        )}
        <p className={settingsUi.footer}>
          Los inicios de sesión permanecen dentro de la extensión: esta página solo ve los resultados, nunca tus cookies ni tokens.
        </p>
        <p className={settingsUi.footer}>
          Spotify Canvas, la presencia de Discord y Escuchar juntos están en{' '}
          <PrefetchLink to="/settings" className={settingsUi.inlineLink}>
            Ajustes
          </PrefetchLink>
          .
        </p>
      </div>
    </div>
  );
}
