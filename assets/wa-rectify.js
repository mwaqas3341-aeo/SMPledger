// "Send to AEO (WhatsApp)": admin-only, manual. Shows who would get which message (with the exact text), and only queues
// the messages after the admin confirms. The worker then sends each AEO a text + Excel file on their own WhatsApp number.
// Usage: waRectify.open({ kind: "inventory" | "consumption", rows: [{school_id, product, dt, aeo_invoice, aeo_qty, head_invoice, head_qty, issue}] })
(function(){
  const esc = s => (s === null || s === undefined) ? "" : String(s).replace(/[&<>"']/g, c => ({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
  let overlay = null;
  function close(){ if(overlay){ overlay.remove(); overlay = null; } }
  function shell(inner){
    close();
    overlay = document.createElement("div");
    overlay.style.cssText = "position:fixed;inset:0;background:rgba(15,23,42,.55);z-index:9999;display:flex;align-items:center;justify-content:center;padding:12px;";
    overlay.innerHTML = `<div style="background:#fff;border-radius:12px;max-width:760px;width:100%;max-height:92vh;overflow:auto;padding:18px 20px;box-shadow:0 20px 50px rgba(0,0,0,.3);">${inner}</div>`;
    overlay.addEventListener("click", e => { if(e.target === overlay) close(); });
    document.body.appendChild(overlay);
    return overlay.firstElementChild;
  }
  async function open(opts){
    const kind = opts.kind, rows = opts.rows || [];
    if(!rows.length){ alert("Nothing to send for this selection."); return; }
    const box = shell(`<h3 style="margin:0 0 8px;">Send to AEO (WhatsApp)</h3><p class="sub">Preparing the preview…</p>`);
    let prev;
    try{
      const { data, error } = await sb.rpc("fn_wa_rectify_preview", { p_kind: kind, p_rows: rows });
      if(error) throw error;
      prev = data;
    }catch(e){ box.innerHTML = `<h3 style="margin:0 0 8px;">Send to AEO (WhatsApp)</h3><p style="color:#b91c1c;">Could not prepare the preview: ${esc(e.message || e)}</p><button class="btn-export" type="button" id="wrClose">Close</button>`; box.querySelector("#wrClose").onclick = close; return; }
    const rec = [...(prev.recipients || []), ...(prev.groups || []).map(g => ({ ...g, group: true }))], noAeo = prev.no_aeo || [];
    const total = rec.reduce((a, r) => a + r.count, 0);
    box.innerHTML = `
      <h3 style="margin:0 0 6px;">Send to AEO (WhatsApp) – ${kind === "inventory" ? "Inventory" : "Consumption"}</h3>
      <p class="sub" style="margin:0 0 8px;">Nothing is sent until you press <b>Send</b>. Each AEO gets a text message with the details and an Excel file, on their own WhatsApp number. A group, if ticked, gets one Excel file with a short caption.</p>
      <p style="background:#fef3c7;border-radius:8px;padding:8px 12px;margin:0 0 10px;font-size:13px;">⚠ These go to <b>individual numbers</b>. WhatsApp can block a number that messages many people who have not messaged it first. Messages are spaced out and count against the daily limit.</p>
      ${rec.length ? `<div style="margin-bottom:8px;"><b>${rec.length}</b> recipient(s), <b>${total}</b> entr${total === 1 ? "y" : "ies"} ·
        <label style="margin-left:8px;"><input type="checkbox" id="wrAll" checked> select all (not groups)</label></div>
      <div style="max-height:200px;overflow:auto;border:1px solid #e5e7eb;border-radius:8px;">
        ${rec.map((r, i) => `<label style="display:flex;gap:8px;align-items:center;padding:6px 10px;border-bottom:1px solid #f1f5f9;${r.has_phone ? "" : "opacity:.6;"}">
          <input type="checkbox" class="wrChk" data-i="${i}" ${r.group ? "" : r.has_phone ? "checked" : "disabled"}>
          <span style="flex:1;"><b>${esc(r.name)}</b> <span class="sub">(${esc(r.markaz)})</span></span>
          <span class="sub">${r.count} entr${r.count === 1 ? "y" : "ies"} · ${r.group ? "<b>WhatsApp group</b> (one file)" : r.has_phone ? "…" + esc(r.phone_tail) : "<span style='color:#b91c1c'>no valid phone number</span>"}</span>
          <button type="button" class="btn-export wrView" data-i="${i}" style="padding:2px 8px;">View message</button></label>`).join("")}
      </div>
      <pre id="wrText" style="display:none;white-space:pre-wrap;background:#f8fafc;border-radius:8px;padding:10px;margin:10px 0 0;font-size:12.5px;max-height:240px;overflow:auto;"></pre>` : `<p style="color:#b91c1c;">No AEO could be found for these schools, so nothing can be sent.</p>`}
      ${noAeo.length ? `<p class="sub" style="margin-top:10px;color:#b45309;">${noAeo.length} school(s) have no AEO set up in SMP Ledger, so they are <b>not</b> included: ${esc(noAeo.slice(0, 8).map(x => x.school + " (" + x.emis + ")").join(", "))}${noAeo.length > 8 ? " …" : ""}. They remain in the list above and in the Excel download.</p>` : ""}
      <div id="wrMsg" class="sub" style="margin-top:8px;"></div>
      <div style="display:flex;gap:8px;justify-content:flex-end;margin-top:12px;">
        <button class="btn-export" type="button" id="wrCancel">Cancel</button>
        ${rec.length ? `<button class="btn-primary" type="button" id="wrSend">Send to selected</button>` : ""}
      </div>`;
    box.querySelector("#wrCancel").onclick = close;
    if(!rec.length) return;
    const pre = box.querySelector("#wrText");
    box.querySelectorAll(".wrView").forEach(b => b.onclick = e => { e.preventDefault(); pre.textContent = rec[Number(b.dataset.i)].text; pre.style.display = ""; });
    const chks = () => [...box.querySelectorAll(".wrChk:not(:disabled)")];
    box.querySelector("#wrAll").onchange = e => chks().forEach(c => { if(!c.disabled && !rec[Number(c.dataset.i)].group) c.checked = e.target.checked; });
    const sendBtn = box.querySelector("#wrSend");
    sendBtn.onclick = async () => {
      const ids = chks().filter(c => c.checked).map(c => rec[Number(c.dataset.i)].profile_id);
      if(!ids.length){ box.querySelector("#wrMsg").textContent = "Select at least one recipient."; return; }
      if(!confirm(`Send this message and Excel file to ${ids.length} recipient(s) on WhatsApp now?`)) return;
      sendBtn.disabled = true; sendBtn.textContent = "Queuing…";
      try{
        const { data, error } = await sb.rpc("fn_wa_rectify_queue", { p_kind: kind, p_rows: rows, p_profile_ids: ids });
        if(error) throw error;
        box.querySelector("#wrMsg").innerHTML = `<b style="color:#047857;">${data.queued} queued.</b> The worker sends them one by one with gaps between them, so it can take a few minutes.` +
          (data.skipped_already_queued ? ` ${data.skipped_already_queued} skipped: a message is already waiting for that recipient.` : "") +
          (data.skipped_no_phone ? ` ${data.skipped_no_phone} skipped: no valid phone number.` : "");
        sendBtn.style.display = "none"; box.querySelector("#wrCancel").textContent = "Close";
      }catch(e){ box.querySelector("#wrMsg").innerHTML = `<span style="color:#b91c1c;">Could not queue: ${esc(e.message || e)}</span>`; sendBtn.disabled = false; sendBtn.textContent = "Send to selected"; }
    };
  }
  window.waRectify = { open, close };
})();
