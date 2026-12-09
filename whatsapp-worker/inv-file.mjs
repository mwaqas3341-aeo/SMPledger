// Sends the "SMP Inventory Position" report: a text message, then an Excel file, to a WhatsApp group.
// The database decides what and when (fn_wa_inv_claim_next, only groups that collect data and have all schools' consumption in);
// this file only builds the .xlsx and sends it. Same writer and the same safety limits as the missing-consumption report.
import { buildXlsx } from './smp-file.mjs';

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const rand = (a, b) => (a + Math.random() * (b - a)) * 1000;
let busy = false;

export async function invFileTick({ db, log, getSock, isConnected }) {
  if (busy || !isConnected()) return;
  busy = true;
  try {
    const { data, error } = await db.rpc('fn_wa_inv_claim_next');
    if (error) { log.warn(error, 'inventory file claim failed'); return; }
    const job = data?.[0];
    if (!job) return;
    try {
      await sleep(rand(job.j_min_gap, job.j_max_gap));
      const sock = getSock();
      const sent = await sock.sendMessage(job.j_jid, { text: job.j_text });
      if (job.j_rows?.length && job.j_columns?.length) {
        await sleep(rand(3, 8));
        // Row colours: RED = less than 1 day of stock left (milk or biscuit); LIGHT YELLOW = that day's consumption not entered
        // (figures are from the previous entry). A red row that is also "not entered" keeps a yellow Remarks cell.
        const lowDay = (r) => [r[6], r[8]].some((d) => typeof d === 'number' && d < 1);
        const notEntered = (r) => String(r[9] ?? '').startsWith('Consumption for');
        const buf = buildXlsx('Inventory Position', job.j_columns, job.j_rows, (r, i) => (lowDay(r) ? (i === 9 && notEntered(r) ? 2 : 3) : (notEntered(r) ? 2 : 0)));
        await sock.sendMessage(job.j_jid, {
          document: buf,
          mimetype: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
          fileName: job.j_file_name || 'SMP-inventory-position.xlsx',
          caption: 'SMP inventory position (Excel)',
        });
      }
      await db.rpc('fn_wa_inv_report_result', { p_id: job.j_id, p_ok: true, p_provider_id: sent?.key?.id });
      log.info({ id: job.j_id }, 'inventory position report sent');
    } catch (e) {
      await db.rpc('fn_wa_inv_report_result', { p_id: job.j_id, p_ok: false, p_error: e.message });
      log.error(e, 'inventory position report failed');
    }
  } finally { busy = false; }
}
