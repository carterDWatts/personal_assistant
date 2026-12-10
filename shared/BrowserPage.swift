// Runs only in WebKit's isolated client world, in the approved top-level document.
enum BrowserPage {
    static let script = #"""
    if (location.origin !== origin) return {error:"The website changed. Read the current page again."};
    const clean = (s, n = 120) => (s || '').replace(/\s+/g,' ').trim().slice(0,n);
    const visible = e => e.isConnected && e.getClientRects().length > 0 &&
      getComputedStyle(e).visibility === 'visible' && !e.closest('[hidden],[inert],[aria-hidden="true"]');
    const label = e => clean(e.labels?.[0]?.innerText || e.getAttribute('aria-label') ||
      e.getAttribute('placeholder') || (e.isContentEditable ? (e.title || e.id || 'Text field') : '') || (e.matches('input[type=submit],input[type=button]') ? e.value : '') || e.innerText || e.title || e.name || e.type);
    const secret = /password|passcode|passkey|one.time|verification.code|security.code|credit.card|card.number|cvv|cvc|api.key|secret|recovery.phrase|cc-/i;
    const privateField = e => /^(password|file|hidden)$/i.test(e.type) ||
      secret.test([e.type,e.name,e.id,e.autocomplete,e.getAttribute('aria-label'),e.labels?.[0]?.innerText].join(' '));
    if ([...document.querySelectorAll('input')].some(e => visible(e) && e.type!=='file' && privateField(e)))
      return {handoff:true, message:"A private field is visible. Hand control to the user."};
    const kind = e => {
      if (e.matches('a[href]')) return 'link';
      if (e.matches('select')) return 'select';
      if (e.isContentEditable) return 'field';
      if (e.matches('textarea,input:not([type]),input[type=text],input[type=email],input[type=tel],input[type=number],input[type=search],input[type=url],input[type=date]')) return 'field';
      return 'button';
    };
    const describe = e => [kind(e), label(e), e.href || '', e.type || '', e.name || '',
      ['field','select'].includes(kind(e)) ? e.value : null, e.formAction || e.form?.action || '', e.form?.method || '', e.disabled, e.readOnly,
      e.options ? [...e.options].map(o=>[o.text,o.value,o.disabled]) : null];
    const state = globalThis.bunnyPage;
    if (op === 'read') {
      const items = [...document.querySelectorAll("a[href],button,input:not([type=hidden]),textarea,select,[role=button],[contenteditable=true],[contenteditable=plaintext-only]")].filter(e =>
        visible(e) && !privateField(e) && !e.disabled && !e.readOnly && (!e.parentElement?.closest('[contenteditable]'))).slice(0,2000);
      globalThis.bunnyPage = {token, url:location.href, items, signatures:items.map(e=>JSON.stringify(describe(e)))};
      const controls = items.slice(offset*20, offset*20+20).map((e,i) => {
        const row = {control:offset*20+i+1, kind:kind(e), label:label(e)};
        if (e.options) row.options = [...e.options].slice(0,16).map(o=>clean(o.text,45));
        return row;
      });
      const walker = document.createTreeWalker(document.body || document.documentElement,NodeFilter.SHOW_TEXT);
      let n, text = '', scanned = 0;
      while ((n=walker.nextNode()) && text.length < (offset+1)*3500+1 && scanned++ < 30000) {
        const p=n.parentElement;
        if (p && !p.closest('script,style,noscript,textarea,select,option,[contenteditable],[hidden],[aria-hidden=true]') && visible(p))
          text += clean(n.textContent,4000)+' ';
      }
      return {snapshot:token,title:clean(document.title),site:location.origin,
        text:text.slice(offset*3500,(offset+1)*3500),controls,
        next_offset:(items.length>(offset+1)*20 || text.length>(offset+1)*3500)?offset+1:null};
    }
    if (!state || state.token !== token || state.url !== location.href) return {error:"The page changed. Read it again."};
    const resolve = i => {
      const e=state.items[i-1];
      if (!e || !visible(e) || privateField(e) || e.disabled || e.readOnly ||
          JSON.stringify(describe(e)) !== state.signatures[i-1]) throw Error('stale');
      return e;
    };
    try {
      if (op === 'follow') {
        const e=resolve(steps[0].control);
        if (kind(e)!=='link' || new URL(e.href).origin!==origin || e.hasAttribute('download'))
          return {error:"Only ordinary links on the approved site can be followed. Open another site separately."};
        const href=e.getAttribute('href') || '';
        if (!href || href.startsWith('#') || /delete|remove|submit|unsubscribe|logout|sign.out|purchase|checkout|confirm|approve|cancel|send/i.test(label(e)+' '+href))
          return {error:"This link may perform an action. Use act to review its activation."};
        return {url:e.href};
      }
      const review = [];
      let routine = true, searchFields = true, requestedFields = true;
      const request = settingsRequest.toLowerCase();
      const words = s => s.toLowerCase().trim().replace(/\s+/g,' ');

      for (const [index,step] of steps.entries()) {
        const e=resolve(step.control), k=kind(e), name=label(e) || k;
        if ('value' in step) {
          if (!['field','select'].includes(k) || typeof step.value !== 'string' || step.value.length>2000) return {error:"Unsupported field."};
          if (k==='select' && [...e.options].filter(o=>o.text===step.value && !o.disabled).length!==1) return {error:"Choose a listed option."};
          const search = e.type==='search' || (e.form?.getAttribute('role')==='search' && k==='field');
          const setting = scope==='settings' && !!step.value.trim() &&
            request.includes(words(name)) && request.includes(words(step.value)) && !e.isContentEditable;
          searchFields &&= search;
          requestedFields &&= setting;
          routine &&= search || setting;
          review.push(name+' → '+step.value);
        } else {
          if ((k!=='button' && !(k==='link' && new URL(e.href).origin===origin && !e.hasAttribute('download'))) || index !== steps.length-1) return {error:"Place one button click last, after the fields."};
          const title = words(name);
          const pane = e.getAttribute('role') === 'tab' && e.getAttribute('aria-controls') && !e.form;
          const navigation = index===0 && (pane || /^(?:account settings|settings|preferences|manage (?:my )?(?:plan|membership|subscription)|show (?:more|less)|next page|previous page)$/.test(title));
          const search = searchFields && /^(?:search|show results)$/.test(title);
          const settings = scope==='settings' && requestedFields && index>0 && /^(?:save|save (?:changes|preferences|settings)|apply changes)$/.test(title);
          const renewal = scope==='renewal' && index===0 &&
            /^(?:(?:yes,? |confirm |continue to )?(?:cancel|end) (?:my |the )?(?:subscription|membership|plan)|(?:turn off|disable|stop|cancel) (?:automatic |auto[- ]?)?renewal|confirm cancellation)$/.test(title);
          routine &&= navigation || search || settings || renewal;
          review.push('Press '+name);
        }
      }
      if (op==='preview') return {review,routine};
      if (op!=='apply') return {error:"Unsupported operation."};
      globalThis.bunnyPage=null;
      for (const step of steps) {
        const e=resolve(step.control);
        if (!('value' in step)) { e.click(); continue; }
        if (kind(e)==='select') e.selectedIndex=[...e.options].findIndex(o=>o.text===step.value);
        else if (e.isContentEditable) e.textContent=step.value;
        else {
          const prototype=e instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
          Object.getOwnPropertyDescriptor(prototype,'value').set.call(e,step.value);
        }
        e.dispatchEvent(new Event('input',{bubbles:true}));
        e.dispatchEvent(new Event('change',{bubbles:true}));
      }
      return {dispatched:true,message:"Read the page to verify the result. A dispatched action is not confirmation from the site."};
    } catch { return {error:"The page changed. Inspect it before retrying; earlier fields may already have been applied."}; }
    """#
}
