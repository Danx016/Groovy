import { useCallback, type ReactNode } from 'react';
import { useRememberedConfirm } from '@/components/ConfirmDialog';
import { usePlayer } from '@/state/player';

/** Set once the user ticks "Don't show this again". */
const DISMISSED_KEY = 'bitchord:automix-memory-warning';

/**
 * Turning Automix on, through a warning about its memory use until the user
 * dismisses it for good (Settings → Crossfade, and the Up Next menu).
 * Analysing a new song runs essentia and two ONNX models
 * (playback/automix/analysis), measured at up to ~1 GB for about a minute;
 * between songs it uses no more than without Automix.
 *
 * Render `dialog` wherever `turnOn` is called from.
 */
export function useTurnOnAutomix(): { turnOn: () => void; dialog: ReactNode } {
  const enable = useCallback(() => usePlayer.getState().setAutomix(true), []);
  const { ask, dialog } = useRememberedConfirm(DISMISSED_KEY, enable, {
    title: 'Automix usa más memoria',
    confirmLabel: 'Activar Automix',
    children: (
      <>
        <p>
          Automix analiza cada canción nueva con modelos en el dispositivo para detectar su ritmo, tonalidad y voces. Mientras lo
          hace, durante aproximadamente un minuto cada vez que suena una canción nueva, BitChord puede usar alrededor de 1 GB de memoria.
        </p>
        <p>El resto del tiempo no usa más memoria de lo habitual. En un equipo con poca memoria libre, otras aplicaciones podrían ir más lento mientras tanto.</p>
      </>
    ),
  });

  const turnOn = useCallback(() => {
    if (!usePlayer.getState().automix) ask();
  }, [ask]);

  return { turnOn, dialog };
}
