import { Download } from 'lucide-react';
import { PageHeader } from '@/components/PageHeader';
import { setDownloadSettings, useDownloadSettings, type DownloadQuality } from '@/playback/download';
import { Select } from '@/components/Select';
import { settingsUi } from './settingsStyles';

const QUALITIES = [
  { value: 'auto', label: 'Auto' },
  { value: 'high', label: 'Alta (YouTube)' },
  { value: 'lossless', label: 'Sin pérdida (complementos)' },
];

/** Downloads: which copy a saved song is. */
export default function DownloadsSettingsPage() {
  const quality = useDownloadSettings((s) => s.quality);

  return (
    <div className={settingsUi.centered}>
      <PageHeader title="Descargas" back fallback="/settings" />
      <div className={settingsUi.body}>
        <section className={settingsUi.group}>
          <label className={settingsUi.controlRow}>
            <span className={settingsUi.rowIcon} aria-hidden="true">
              <Download size={18} />
            </span>
            <span className={settingsUi.rowLabel}>Calidad de descarga</span>
            <Select label="Calidad de descarga" value={quality} options={QUALITIES} onChange={(value) => setDownloadSettings({ quality: value as DownloadQuality })} />
          </label>
        </section>
      </div>
    </div>
  );
}
