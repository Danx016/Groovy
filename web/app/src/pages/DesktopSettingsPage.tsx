import { Monitor } from 'lucide-react';
import { PageHeader } from '@/components/PageHeader';
import { desktop, useDesktopSettings, useSetDesktopSettings } from '@/desktop';
import { Toggle } from './IntegrationSettings';
import { settingsUi } from './settingsStyles';

/** Desktop app window behaviour. */
export default function DesktopSettingsPage() {
  const settings = useDesktopSettings();
  const set = useSetDesktopSettings();
  const mac = desktop?.platform === 'darwin';

  return (
    <div className={settingsUi.centered}>
      <PageHeader title="Escritorio" back fallback="/settings" />
      <div className={settingsUi.body}>
        <section className={settingsUi.group}>
          <Toggle
            label={mac ? 'Mantener en la barra de menús al cerrar' : 'Mantener en la bandeja del sistema al cerrar'}
            detail={
              mac
                ? 'Cerrar la ventana mantiene la música sonando. Sal desde el icono de la barra de menús o con ⌘Q.'
                : 'Cerrar la ventana mantiene la música sonando. Sal desde el icono de la bandeja.'
            }
            icon={<Monitor size={18} />}
            checked={settings.data?.closeToTray ?? true}
            onChange={(on) => set.mutate({ closeToTray: on })}
          />
        </section>
      </div>
    </div>
  );
}
