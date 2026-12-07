import Foundation

/// JavaScript run in the in-app browser through callAsyncJavaScript, in an
/// isolated content world: the page's own scripts can't see or tamper with it.
/// Each body receives its arguments as named variables.
enum PageScript {
    /// Shared helpers. Elements the model can act on get a `data-cocode` number.
    static let prelude = #"""
    const C = (globalThis.__cocode ||= {});
    C.interactive = 'a[href],button,input,select,textarea,summary,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=option],[contenteditable=""],[contenteditable=true],[onclick]';
    C.visible = (el) => {
      const r = el.getBoundingClientRect();
      if (r.width < 2 || r.height < 2) return false;
      const s = getComputedStyle(el);
      return s.visibility !== 'hidden' && s.display !== 'none' && Number(s.opacity) > 0.05;
    };
    // A typed value is never a label: it would leak passwords into the page summary.
    // Only buttons (<input type=submit> and the like) are labelled by their value.
    C.buttonValue = (el) => el.tagName === 'INPUT' && /^(submit|button|reset)$/i.test(el.type) ? el.value : '';
    C.label = (el) => {
      const t = (el.getAttribute('aria-label') || el.innerText || C.buttonValue(el) || el.placeholder ||
                 el.getAttribute('title') || el.getAttribute('alt') || el.name || '').replace(/\s+/g, ' ').trim();
      if (!t && el.id) {
        const l = document.querySelector('label[for="' + CSS.escape(el.id) + '"]');
        if (l) return l.innerText.replace(/\s+/g, ' ').trim().slice(0, 80);
      }
      return t.slice(0, 80);
    };
    C.sensitive = (el) => {
      const hay = [el.type, el.name, el.id, el.autocomplete, el.placeholder, el.getAttribute('aria-label')]
        .join(' ').toLowerCase();
      // Short words only as whole words, so "shipping" or "compass" don't count.
      return el.type === 'password' ||
        /password|passwd|passcode|密码|card|cc-|cvc|cvv|卡号|身份证|验证码|one-time-code/.test(hay) ||
        /(^|[^a-z])(pass|pin|otp|ssn)([^a-z]|$)/.test(hay);
    };
    C.submits = (el) => {
      const tag = el.tagName.toLowerCase();
      const text = C.label(el).toLowerCase();
      const isButton = tag === 'button' || (tag === 'input' && /submit|button|image/.test(el.type));
      if (isButton && (el.type === 'submit' || el.form)) return true;
      return /pay|buy|order|checkout|purchase|submit|send|confirm|delete|remove|支付|付款|购买|下单|提交|发送|确认|删除|转账/.test(text);
    };
    C.find = (i) => document.querySelector('[data-cocode="' + Number(i) + '"]');
    C.flash = (el) => {
      const old = el.style.outline;
      el.style.outline = '3px solid #FFE27A';
      setTimeout(() => { el.style.outline = old; }, 1200);
    };
    """#

    /// Page text plus a numbered list of interactive elements on screen.
    static let read = prelude + #"""
    document.querySelectorAll('[data-cocode]').forEach(e => e.removeAttribute('data-cocode'));
    const items = [];
    let n = 0;
    for (const el of document.querySelectorAll(C.interactive)) {
      if (!C.visible(el) || el.disabled) continue;
      if (n >= maxElements) break;
      n += 1;
      el.setAttribute('data-cocode', String(n));
      const tag = el.tagName.toLowerCase();
      const r = el.getBoundingClientRect();
      items.push({
        i: n, tag, type: el.type || el.getAttribute('role') || '',
        label: C.label(el),
        href: tag === 'a' ? (el.getAttribute('href') || '').slice(0, 120) : undefined,
        value: (tag === 'input' || tag === 'textarea') && !C.sensitive(el) ? String(el.value || '').slice(0, 60) : undefined,
        checked: el.type === 'checkbox' || el.type === 'radio' ? el.checked : undefined,
        options: tag === 'select' ? Array.from(el.options).slice(0, 20).map(o => o.text.trim()) : undefined,
        sensitive: C.sensitive(el) || undefined,
        submits: C.submits(el) || undefined,
        offscreen: r.bottom < 0 || r.top > innerHeight || undefined,
      });
    }
    const text = (document.body ? document.body.innerText : '').replace(/\n{3,}/g, '\n\n').slice(0, maxText);
    return { url: location.href, title: document.title, scrollY: Math.round(scrollY),
             pageHeight: document.documentElement.scrollHeight, viewport: innerHeight, text, elements: items };
    """#

    /// Describes element `i` for the approval prompt.
    static let describe = prelude + #"""
    const el = C.find(index);
    if (!el) return null;
    return { tag: el.tagName.toLowerCase(), type: el.type || '', label: C.label(el),
             sensitive: C.sensitive(el), submits: C.submits(el) };
    """#

    static let click = prelude + #"""
    const el = C.find(index);
    if (!el) return { ok: false, error: 'No element ' + index + '; call browser_read again.' };
    // The page can move data-cocode while the app waits; check again right before acting.
    if (recheck && C.submits(el)) return { ok: false, error: 'The element changed since it was checked; call browser_read again.' };
    el.scrollIntoView({ block: 'center', inline: 'center' });
    C.flash(el);
    el.focus();
    el.click();
    return { ok: true };
    """#

    /// Types into an input, textarea, select or contenteditable element. Uses
    /// the native value setter so React and Vue notice the change.
    static let type = prelude + #"""
    const el = C.find(index);
    if (!el) return { ok: false, error: 'No element ' + index + '; call browser_read again.' };
    // Checked again right before typing: the page can move data-cocode while the app waits.
    if (C.sensitive(el)) return { ok: false, error: 'That field looks like a password or payment field. Ask the user to fill it in themselves in the Browser tab.' };
    if (recheck && C.submits(el)) return { ok: false, error: 'The element changed since it was checked; call browser_read again.' };
    el.scrollIntoView({ block: 'center' });
    C.flash(el);
    el.focus();
    const tag = el.tagName.toLowerCase();
    if (tag === 'select') {
      const want = String(text).trim().toLowerCase();
      const opt = Array.from(el.options).find(o => o.text.trim().toLowerCase() === want || o.value.toLowerCase() === want)
               || Array.from(el.options).find(o => o.text.toLowerCase().includes(want));
      if (!opt) return { ok: false, error: 'No option matching ' + text };
      el.value = opt.value;
    } else if (el.isContentEditable) {
      el.textContent = text;
    } else {
      const proto = tag === 'textarea' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
      Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, text);
    }
    el.dispatchEvent(new Event('input', { bubbles: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
    if (submit) {
      const key = { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true };
      el.dispatchEvent(new KeyboardEvent('keydown', key));
      el.dispatchEvent(new KeyboardEvent('keyup', key));
      if (el.form) { el.form.requestSubmit ? el.form.requestSubmit() : el.form.submit(); }
    }
    return { ok: true };
    """#

    static let scroll = #"""
    const amount = direction === 'up' ? -innerHeight * 0.8 : direction === 'top' ? -scrollY : innerHeight * 0.8;
    scrollBy({ top: amount, behavior: 'instant' });
    return { scrollY: Math.round(scrollY), pageHeight: document.documentElement.scrollHeight };
    """#
}
