// Sends the "please rectify" message to ONE AEO on the AEO's own WhatsApp number: a text message, then an Excel file.
// Jobs exist only when an admin pressed "Send to AEO" in SMP Ledger (nothing is automatic).
// The database decides what and when (fn_wa_rectify_claim_next: daily cap, emergency stop, dry run); this file only builds the .xlsx and sends it.
import { buildXlsx } from './smp-file.mjs';

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const rand = (a, b) => (a + Math.random() * (b - a)) * 1000;
let busy = false;

export async function rectifyFileTick({ db, log, getSock, isConnected }) {
  if (busy || !isConnected()) return;
  busy = true;
  try {
    const { data, error } = await db.rpc('fn_wa_rectify_claim_next');
    if (error) { log.warn(error, 'rectify claim failed'); return; }
    const job = data?.[0];
    if (!job) return;
    try {
      await sleep(rand(job.j_min_gap, job.j_max_gap));
      const sock = getSock();
      // Individual numbers: check the number is on WhatsApp first; if not, fail for good (no retries, no wasted budget).
      const isGroup = job.j_phone.endsWith('@g.us');
      const jid = isGroup ? job.j_phone : `${job.j_phone}@s.whatsapp.net`;
      const res = isGroup ? [{ exists: true, jid }] : await sock.onWhatsApp(jid);
      if (!res?.[0]?.exists) {
        await db.rpc('fn_wa_rectify_report_result', { p_id: job.j_id, p_ok: false, p_error: 'This number is not on WhatsApp', p_permanent: true });
        log.warn({ id: job.j_id }, 'rectify: number not on WhatsApp');
        return;
      }
      let sent = isGroup ? null : await sock.sendMessage(res[0].jid || jid, { text: job.j_text });
      if (job.j_rows?.length && job.j_columns?.length) {
        await sleep(rand(3, 8));
        // Yellow = quantity / invoice differs, red = AEO entered but the head teacher has not reported.
        const buf = buildXlsx('To rectify', job.j_columns, job.j_rows, (r, i) => (i === 10 ? (String(r[10]).startsWith('Not reported') || String(r[10]).includes('has not') ? 3 : 2) : 0));
        const doc = await sock.sendMessage(res[0].jid || jid, {
          document: buf,
          mimetype: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
          fileName: job.j_file_name || 'SMP-rectification.xlsx',
          caption: isGroup ? job.j_text : 'SMP entries to rectify (Excel)',
        });
        sent = sent || doc;
      }
      await db.rpc('fn_wa_rectify_report_result', { p_id: job.j_id, p_ok: true, p_provider_id: sent?.key?.id });
      log.info({ id: job.j_id }, 'rectify message sent');
    } catch (e) {
      await db.rpc('fn_wa_rectify_report_result', { p_id: job.j_id, p_ok: false, p_error: e.message });
      log.error(e, 'rectify message failed');
    }
  } finally { busy = false; }
}
