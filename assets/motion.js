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
