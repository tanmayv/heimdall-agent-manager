/** Output of one process or script run, read from its machine. Never in the store. Keyed by run and process. */
import { useEffect, useRef, useState } from 'react';
import type { AppRun } from '../../api/endpoints/apps';
import { apiErrorText, queryErrorStatus } from '../../api/cookieFetch';
import { readRunLog } from './appsClient';
import { runIsOpen } from './appsModel';
import { Notice } from './Notice';
import { OutputBox } from './parts';

const EVERY_MS = 3000;

export function RunOutput({ run, process, label }: { run: AppRun; process: string; label: string }) {
  const [lines, setLines] = useState<string[]>([]);
  const [problem, setProblem] = useState('');
  const total = useRef(0);
  const live = runIsOpen(run);
  // Read again when the run moves on, and while it is open and looked at.
  useEffect(() => {
    let gone = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let reading = false;
    const read = async () => {
      if (timer) clearTimeout(timer);
      if (reading || document.hidden) return; // it goes on when it is looked at again
      reading = true;
      try {
        const log = await readRunLog(run.run_id, process, total.current);
        if (gone) return;
        total.current = log.total;
        setLines(log.lines);
        setProblem('');
      } catch (error) {
        if (gone) return;
        // 404 is "no output yet".
        setProblem(queryErrorStatus(error) === 404 ? '' : apiErrorText(error));
      } finally {
        reading = false;
      }
      if (live) timer = setTimeout(() => void read(), EVERY_MS);
    };
    const looked = () => { if (!document.hidden) void read(); };
    void read();
    document.addEventListener('visibilitychange', looked);
    return () => { gone = true; if (timer) clearTimeout(timer); document.removeEventListener('visibilitychange', looked); };
  }, [run.run_id, run.status, process, live]);
  return (
    <div className="flex flex-col gap-2">
      {problem ? <Notice tone="warning" title="The output could not be read">{problem}</Notice> : null}
      <OutputBox label={label} lines={lines} empty={live ? 'No output yet.' : 'No output.'} live={live} />
    </div>
  );
}
