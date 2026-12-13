import { useMutation, useQuery } from '@tanstack/react-query';
import { ChevronDown, ChevronUp, Plus, Trash2 } from 'lucide-react';
import { useEffect, useState } from 'react';
import { ConfirmDialog } from '@/components/ConfirmDialog';
import { Dialog, DialogButton, dialogField } from '@/components/Dialog';
import { toast } from '@/state/toast';
import { PageHeader } from '@/components/PageHeader';
import { Select } from '@/components/Select';
import { config } from '@/config';
import { useParty } from '@/party/listenTogether';
import {
  addonName,
  addonsEditor,
  checkHealth,
  DEFAULT_LENGTH_SLACK_SEC,
  duplicateOf,
  ensureAddonsLoaded,
  identifyAddon,
  MAX_LENGTH_SLACK_SEC,
  MIN_LENGTH_SLACK_SEC,
  useAddons,
  type AddonConfig,
  type AddonHealth,
} from '@/addons/store';
import { Toggle } from './IntegrationSettings';
import { settingsUi } from './settingsStyles';

/** The phone's "Track length tolerance" slider, as a menu: 0 to 10 seconds. */
const SLACK_CHOICES = Array.from({ length: MAX_LENGTH_SLACK_SEC - MIN_LENGTH_SLACK_SEC + 1 }, (_, i) => {
  const sec = MIN_LENGTH_SLACK_SEC + i;
  return { value: sec, label: `${sec} s${sec === DEFAULT_LENGTH_SLACK_SEC ? ' (predeterminado)' : ''}` };
});

/** Addons (the phone's Sources screen, for addons): add, test, order, switch off, pick a quality. */
export default function AddonsPage() {
  const loaded = useAddons((s) => s.loaded);
  const sources = useAddons((s) => s.sources);
  const playFromAddons = useAddons((s) => s.playFromAddons);
  const setPlayFromAddons = useAddons((s) => s.setPlayFromAddons);
  const directSourceStream = useAddons((s) => s.directSourceStream);
  const setDirectSourceStream = useAddons((s) => s.setDirectSourceStream);
  const lengthSlackSec = useAddons((s) => s.lengthSlackSec);
  const setLengthSlackSec = useAddons((s) => s.setLengthSlackSec);
  const inParty = useParty((s) => !!s.code);
  useEffect(() => void ensureAddonsLoaded(), []);

  if (!config.desktop) {
    return (
      <div className={settingsUi.centered}>
        <PageHeader title="Complementos" back fallback="/settings" />
        <p className={`${settingsUi.footer} mt-5`}>Los complementos están disponibles en la app de escritorio de BitChord y en la app de Android.</p>
      </div>
    );
  }

  return (
    <div className={settingsUi.centered}>
      <PageHeader title="Complementos" back fallback="/settings" />
      <div className={settingsUi.body}>
        <section className={settingsUi.group}>
          <Toggle
            label="Reproducir desde complementos"
            detail="Cuando un complemento tiene una canción, reprodúcela desde ahí con la mejor calidad que ofrezca. YouTube Music reproduce el resto."
            checked={playFromAddons}
            onChange={setPlayFromAddons}
          />
          {/* Off for the length of a party, as on the phone: a sync must never wait on an addon. */}
          <Toggle
            label="Transmisión directa de fuente"
            detail={
              inParty
                ? 'Desactivado mientras estás en una sesión de Escuchar juntos.'
                : 'Espera a tus complementos antes de iniciar una canción para reproducirla desde ellos desde la primera nota. Si está desactivado, empieza con el primero que responda y una copia mejor toma el relevo a mitad de la canción.'
            }
            checked={directSourceStream && !inParty}
            onChange={setDirectSourceStream}
            disabled={inParty}
          />
          <div className={settingsUi.integrationPlain}>
            <span className={settingsUi.integrationName}>Tolerancia de duración de pista</span>
            <Select<number>
              value={lengthSlackSec}
              options={SLACK_CHOICES}
              onChange={setLengthSlackSec}
              label="Tolerancia de duración de pista"
            />
          </div>
        </section>
        <p className={settingsUi.footer}>
          Cuánto puede diferir la copia de un complemento respecto a la duración de la canción para seguir contando como la misma
          grabación. Un valor mayor acepta más coincidencias; uno menor es más estricto. El predeterminado es {DEFAULT_LENGTH_SLACK_SEC} segundos.
          Cuando una canción se reproduce desde YouTube, los complementos siguen buscando y una copia sin pérdida, o claramente
          mejor que la de YouTube, toma el relevo. Mejorar calidad y Volver al original en el menú de la canción lo hacen manualmente.
        </p>

        <h2 className={settingsUi.sectionHeader}>Tus complementos</h2>
        <section className={settingsUi.group}>
          {loaded && sources.map((source, i) => <AddonRow key={source.id} source={source} first={i === 0} last={i === sources.length - 1} />)}
          <AddAddon />
        </section>
        <p className={settingsUi.footer}>
          Un complemento es un servidor que alojas o del que recibiste un enlace. BitChord le pide canciones por HTTP simple; no se descarga ni ejecuta código.
          Los complementos se consultan en este orden, antes que YouTube Music.
        </p>
      </div>
    </div>
  );
}

function healthLine(health: AddonHealth | undefined, pending: boolean): { text: string; tone: string } {
  if (pending || !health) return { text: 'Comprobando…', tone: 'text-secondary' };
  if (health.kind === 'ok') return { text: health.detail ? `Funcionando · ${health.detail}` : 'Funcionando', tone: 'text-secondary' };
  if (health.kind === 'rejected') return { text: health.reason, tone: 'text-red' };
  return { text: `Sin respuesta: ${health.reason}`, tone: 'text-secondary' };
}

function AddonRow({ source, first, last }: { source: AddonConfig; first: boolean; last: boolean }) {
  const [confirming, setConfirming] = useState(false);
  const [explainOutdated, setExplainOutdated] = useState(false);
  const health = useQuery({
    queryKey: ['addons', 'health', source.id, source.baseUrl, source.pickedQuality],
    queryFn: () => checkHealth(source),
    staleTime: 60_000,
    enabled: source.enabled,
  });
  const line = source.enabled ? healthLine(health.data, health.isFetching) : { text: 'Desactivado', tone: 'text-secondary' };
  const dot = !source.enabled ? 'bg-tertiary' : health.data?.kind === 'ok' ? 'bg-green' : health.data?.kind === 'rejected' ? 'bg-red' : 'bg-tertiary';
  let host = '';
  try {
    host = new URL(source.baseUrl).host;
  } catch {
    host = source.baseUrl;
  }

  return (
    <div className={`${settingsUi.row} flex-wrap gap-y-2`}>
      <div className="flex min-w-0 flex-1 items-start gap-3">
        <span className={`mt-[7px] size-2 flex-none rounded-full ${dot}`} aria-hidden />
        <div className={`${settingsUi.rowText} min-w-0`}>
          <span className="truncate">{addonName(source)}</span>
          <span className={`${settingsUi.rowDetail} truncate`}>{host}</span>
          <span className={`${settingsUi.rowDetail} ${line.tone}`}>{line.text}</span>
          {source.bitchordAuth === false && (
            <button className={`${settingsUi.rowDetail} w-fit text-start underline-offset-2 hover:underline`} onClick={() => setExplainOutdated(true)}>
              Complemento desactualizado
            </button>
          )}
          {source.bitchordAuth === true && <span className={settingsUi.rowDetail}>Solicita verificación de BitChord</span>}
        </div>
      </div>
      <div className="flex flex-none items-center gap-1.5">
        {source.qualityOptions.length > 1 && (
          <Select<string>
            label={`Calidad para ${addonName(source)}`}
            value={source.pickedQuality ?? source.qualityOptions[0]!.value}
            options={source.qualityOptions.map((o) => ({ value: o.value, label: o.label }))}
            onChange={(value) => addonsEditor.setPickedQuality(source.id, value === source.qualityOptions[0]!.value ? null : value)}
          />
        )}
        <button className={iconButton} disabled={first} onClick={() => addonsEditor.move(source.id, -1)} aria-label="Consultar antes">
          <ChevronUp size={16} />
        </button>
        <button className={iconButton} disabled={last} onClick={() => addonsEditor.move(source.id, 1)} aria-label="Consultar después">
          <ChevronDown size={16} />
        </button>
        <button className={iconButton} onClick={() => setConfirming(true)} aria-label={`Eliminar ${addonName(source)}`}>
          <Trash2 size={15} />
        </button>
        <input
          type="checkbox"
          className={settingsUi.switch}
          checked={source.enabled}
          onChange={(e) => addonsEditor.setEnabled(source.id, e.currentTarget.checked)}
          aria-label={`Usar ${addonName(source)}`}
        />
      </div>
      {confirming && (
        <ConfirmDialog
          title={`¿Eliminar ${addonName(source)}?`}
          confirmLabel="Eliminar"
          onConfirm={() => {
            setConfirming(false);
            addonsEditor.remove(source.id);
          }}
          onCancel={() => setConfirming(false)}
        >
          BitChord dejará de pedirle canciones. Puedes volver a añadirlo con su URL.
        </ConfirmDialog>
      )}
      {explainOutdated && (
        <ConfirmDialog title="Complemento desactualizado" confirmLabel="Aceptar" onConfirm={() => setExplainOutdated(false)} onCancel={() => setExplainOutdated(false)}>
          Este complemento está desactualizado. Sigue funcionando, pero pide a su desarrollador que lo actualice siguiendo la documentación más reciente de complementos de BitChord.
        </ConfirmDialog>
      )}
    </div>
  );
}

const iconButton = 'grid size-7 place-items-center rounded-full text-secondary hover:bg-quaternary disabled:opacity-30 disabled:hover:bg-transparent';

/** The phone's "Add an addon" row: a popup asks for the URL and identifies the addon before saving it. */
function AddAddon() {
  const [open, setOpen] = useState(false);
  return (
    <>
      <button className={`${settingsUi.row} w-full cursor-pointer gap-3 text-start`} onClick={() => setOpen(true)}>
        <span className="grid size-7 flex-none place-items-center rounded-full bg-key-bg text-white" aria-hidden="true">
          <Plus size={16} strokeWidth={2.4} />
        </span>
        <span className={settingsUi.rowText}>
          <span className="text-key">Añadir un complemento</span>
          <span className={settingsUi.rowDetail}>Apunta BitChord a un servidor de complementos que alojes o del que tengas un enlace</span>
        </span>
      </button>
      {open && <AddAddonDialog onClose={() => setOpen(false)} />}
    </>
  );
}

function AddAddonDialog({ onClose }: { onClose: () => void }) {
  const [url, setUrl] = useState('');
  const add = useMutation({
    mutationFn: async (raw: string) => {
      const duplicate = duplicateOf(raw);
      if (duplicate) throw new Error(`${addonName(duplicate)} ya usa esta dirección`);
      return identifyAddon(raw);
    },
    onSuccess: (source) => {
      addonsEditor.add(source);
      toast(`Se añadió ${addonName(source)}`);
      onClose();
    },
  });
  const submit = () => {
    if (url.trim() && !add.isPending) add.mutate(url.trim());
  };
  return (
    <Dialog
      title="Añadir un complemento"
      description="Pega la URL del complemento, ya sea su raíz o su manifest.json. BitChord lee lo que puede buscar y transmitir, y luego le pide pistas por HTTP simple."
      onClose={onClose}
      onSubmit={submit}
      actions={
        <>
          <DialogButton onClick={onClose}>Cancelar</DialogButton>
          <DialogButton tone="primary" type="submit" disabled={!url.trim() || add.isPending}>
            {add.isPending ? 'Comprobando…' : 'Añadir'}
          </DialogButton>
        </>
      }
    >
      <div className="flex flex-col gap-1.5">
        <input
          className={dialogField}
          type="url"
          placeholder="https://addon.example.com"
          value={url}
          spellCheck={false}
          autoComplete="off"
          autoFocus
          onChange={(e) => {
            setUrl(e.currentTarget.value);
            add.reset();
          }}
          aria-label="URL del complemento"
          aria-invalid={!!add.error}
        />
        {add.error && <span className="type-callout text-red">{add.error.message}</span>}
      </div>
    </Dialog>
  );
}
