// SMP Ledger - palette choice (remembered on this device). Presentation only; safe if storage is blocked.
(function(){
  var KEY='smp_palette', names={forest:'Forest',brass:'Brass & Pine',terracotta:'Terracotta',ocean:'Ocean'};
  function get(){ try{ return localStorage.getItem(KEY)||'forest'; }catch(e){ return 'forest'; } }
  function apply(p){ if(!names[p]) p='forest'; if(p==='forest') document.documentElement.removeAttribute('data-palette'); else document.documentElement.setAttribute('data-palette',p); }
  apply(get());
  function inject(){
    var right=document.querySelector('#topbar .right');
    if(!right || document.getElementById('smpPalette')) return;
    var s=document.createElement('select'); s.id='smpPalette'; s.title='Colour palette'; s.setAttribute('aria-label','Colour palette');
    Object.keys(names).forEach(function(k){ var o=document.createElement('option'); o.value=k; o.textContent=names[k]; s.appendChild(o); });
    s.value=get();
    s.addEventListener('change',function(){ try{ localStorage.setItem(KEY,s.value); }catch(e){} apply(s.value); });
    right.insertBefore(s,right.firstChild);
  }
  function start(){ inject(); try{ new MutationObserver(inject).observe(document.body,{childList:true,subtree:true}); }catch(e){} }
  if(document.readyState==='loading') document.addEventListener('DOMContentLoaded',start); else start();
})();

// SMP Ledger - count-up for dashboard numbers (presentation only). Any ".stat .n" number rolls from its previous value to the new one
// when a filter is applied, data is reloaded or a record is added. First appearance rolls up from 0. Final text is always the exact value.
(function(){
  var reduce=false; try{ reduce=window.matchMedia('(prefers-reduced-motion: reduce)').matches; }catch(e){}
  var last={}, DUR=650, queued=false;
  function parse(t){ var m=/^\s*(-?[\d,]+(?:\.(\d+))?)\s*(%?)\s*$/.exec(t||''); if(!m) return null;
    return {v:parseFloat(m[1].replace(/,/g,'')), dec:m[2]?m[2].length:0, pct:m[3]||'', comma:m[1].indexOf(',')>-1}; }
  function fmt(v,p){ var s=p.dec?v.toFixed(p.dec):String(Math.round(v)); if(p.comma||Math.abs(v)>=1000){ var a=s.split('.'); a[0]=a[0].replace(/\B(?=(\d{3})+(?!\d))/g,','); s=a.join('.'); } return s+p.pct; }
  function key(el){ var st=el.closest('.stat'); var l=st&&st.querySelector('.l'); return location.pathname+'|'+(l?l.textContent.trim():'')+'|'+(el.id||''); }
  function run(el){
    var txt=el.textContent;
    if(el._cuLast===txt || el._cuFinal===txt) return;      // our own write, or already final
    var p=parse(txt); if(!p){ el._cuLast=el._cuFinal=null; return; }
    var k=key(el), from=(el._cuAnim && el._cuCur!=null)? el._cuCur : (last[k]!=null?last[k]:0), to=p.v;
    last[k]=to; el._cuFinal=txt; cancelAnimationFrame(el._cuRaf); el._cuAnim=false;
    if(reduce || from===to || document.hidden){ el._cuLast=txt; return; }
    var t0=null; el._cuAnim=true;
    (function step(ts){
      if(t0===null) t0=ts; var f=Math.min(1,(ts-t0)/DUR), e=1-Math.pow(1-f,3), cur=from+(to-from)*e; el._cuCur=cur;
      var out=f>=1?txt:fmt(cur,p); el._cuLast=out; if(el.textContent!==out) el.textContent=out;
      if(f<1) el._cuRaf=requestAnimationFrame(step); else { el._cuAnim=false; el._cuCur=null; el._cuFinal=txt; }
    })(performance.now());
  }
  function scan(){ queued=false; var list=document.querySelectorAll('.stat .n'); for(var i=0;i<list.length;i++) run(list[i]); }
  function sched(){ if(!queued){ queued=true; requestAnimationFrame(scan); } }
  function start(){ scan(); try{ new MutationObserver(sched).observe(document.body,{childList:true,subtree:true,characterData:true}); }catch(e){} }
  if(document.readyState==='loading') document.addEventListener('DOMContentLoaded',start); else start();
})();
