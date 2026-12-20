import Foundation

/// The two scripts injected into the page. Both return a JSON string.
enum BrowserScripts {
    /// Pure functions shared by both scripts (and evaluated directly by the offline tests in JavaScriptCore).
    /// `vecLocal(loc)`: file:// and loopback only. `vecPayLike(el)`: password / payment-looking field.
    /// `vecGuard(loc, el, op, label, on)`: null if allowed, else a reason starting "hard guard:".
    static let guardFunctions = """
    function vecLocal(loc){
      var h = String(loc.hostname || '').toLowerCase();
      return loc.protocol === 'file:' || h === 'localhost' || h === '127.0.0.1' || h === '::1' || h === '[::1]';
    }
    function vecPayLike(el){
      var tag = String(el.tagName || '').toUpperCase();
      if (tag !== 'INPUT' && tag !== 'TEXTAREA' && tag !== 'SELECT') return false;
      var g = function(n){ return String((el.getAttribute && el.getAttribute(n)) || '').toLowerCase(); };
      var ty = String(el.type || g('type')).toLowerCase(), ac = g('autocomplete');
      var acTok = ac.split(/\\s+/); for (var ti = 0; ti < acTok.length; ti++) { if (acTok[ti].indexOf('cc-') === 0 || acTok[ti] === 'one-time-code' || acTok[ti].indexOf('password') >= 0) return true; }
      if (ty === 'password') return true;
      var s = [el.name, el.id, ac, g('aria-label'), g('placeholder')].join(' ').toLowerCase();
      return /(card[ _-]?(number|num|no|holder)?|cardnumber|ccnum|cc-num|cvv|cvc|csc|iban|security[ _-]?code|expir|routing[ _-]?number|account[ _-]?number)/.test(s) && !/discard|cardio|scorecard/.test(s);
    }
    function vecGuard(loc, el, op, label, on){
      var tag = String(el.tagName || '').toUpperCase(), g = function(n){ return String((el.getAttribute && el.getAttribute(n)) || ''); };
      if ((op === 'setValue' || op === 'focus' || op === 'click') && vecPayLike(el)) return 'hard guard: password and payment fields are never touched';
      if (op === 'scrollIntoView' || op === 'scrollBy') return null;
      if (vecLocal(loc)) return null;
      if (on === false) return null;
      var host = String(loc.hostname || '').toLowerCase();
      if (op === 'click' && host === 'open.spotify.com') {
        var ty = String(el.type || '').toLowerCase();
        if (el.form && (ty === 'submit' || ty === 'image')) return 'hard guard: no form submission on a real site';
        var tid = g('data-testid').toLowerCase(), lab = String(label || '').trim();
        if (tid === 'control-button-playpause' || tid === 'play-button') return null;
        var href = g('href');
        if (tag === 'A' && /^(https:\\/\\/open\\.spotify\\.com)?\\/playlist\\/[A-Za-z0-9]+/.test(href)) return null;
        return 'hard guard: on Spotify only play/pause and playlist links may be clicked';
      }
      return 'hard guard: this page is read-only (' + op + ' refused on ' + (host || loc.protocol) + ')';
    }
    """
    /// Stamps each listed element with data-vector-id="v<N>" (N counts up per page, never reused).
    static func scan(maxItems: Int, maxLabel: Int) -> String {
        """
        (function(MAX, LABMAX){
        try {
        var W = window, D = document;
        var S = W.__vecBr || (W.__vecBr = {nonce: Math.random().toString(36).slice(2, 10), n: 0});
        \(guardFunctions)
        var vw = W.innerWidth, vh = W.innerHeight;
        var SEL = 'a[href],button,input,select,textarea,summary,[role=button],[role=link],[role=checkbox],[role=radio],[role=tab],[role=menuitem],[role=menuitemcheckbox],[role=menuitemradio],[role=switch],[role=textbox],[role=searchbox],[role=combobox],[role=slider],[role=option],[role=treeitem],[contenteditable=""],[contenteditable=true]';
        function txt(s){ return (s == null ? '' : String(s)).replace(/\\s+/g, ' ').trim(); }
        function visRect(el){
          var r = el.getBoundingClientRect();
          if (r.width < 1 || r.height < 1) return null;
          if (r.bottom <= 0 || r.right <= 0 || r.top >= vh || r.left >= vw) return null;
          if (el.tagName === 'INPUT' && el.type === 'hidden') return null;
          if (el.disabled || el.getAttribute('aria-disabled') === 'true') return null;
          if (el.closest('[hidden],[inert]')) return null;
          var cs = W.getComputedStyle(el);
          if (cs.visibility !== 'visible' || cs.display === 'none' || parseFloat(cs.opacity) === 0) return null;
          var x0 = Math.max(r.left, 0), y0 = Math.max(r.top, 0), x1 = Math.min(r.right, vw), y1 = Math.min(r.bottom, vh);
          var top = D.elementFromPoint((x0 + x1) / 2, (y0 + y1) / 2);
          if (!top) return null;
          if (!(el === top || el.contains(top) || top.contains(el))) {
            var lab = top.closest && top.closest('label');
            if (!(lab && el.labels && Array.prototype.indexOf.call(el.labels, lab) >= 0)) return null;
          }
          return {x: x0, y: y0, w: x1 - x0, h: y1 - y0};
        }
        function label(el){
          var t = txt(el.getAttribute('aria-label')); if (t) return t;
          var lb = el.getAttribute('aria-labelledby');
          if (lb) { t = txt(lb.split(/\\s+/).map(function(i){ var e = D.getElementById(i); return e ? e.textContent : ''; }).join(' ')); if (t) return t; }
          var tag = el.tagName;
          if (tag === 'INPUT') {
            var ty = el.type;
            if (ty === 'button' || ty === 'submit' || ty === 'reset') { t = txt(el.value); return t || ty; }
            if (ty === 'image') return txt(el.alt) || txt(el.title) || 'image';
          }
          if (el.labels && el.labels.length) { t = txt(Array.prototype.map.call(el.labels, function(l){ return l.textContent; }).join(' ')); if (t) return t; }
          if (tag !== 'INPUT' && tag !== 'TEXTAREA' && tag !== 'SELECT') {
            t = txt((el.innerText || el.textContent || '').slice(0, 400)); if (t) return t;
            var im = el.querySelector && el.querySelector('img[alt],svg title'); if (im) { t = txt(im.alt || im.textContent); if (t) return t; }
          }
          return txt(el.getAttribute('placeholder')) || txt(el.title) || txt(el.getAttribute('name')) || '';
        }
        var out = [], truncated = false;
        var els = D.querySelectorAll(SEL);
        for (var i = 0; i < els.length; i++) {
          var el = els[i];
          var r = visRect(el); if (!r) continue;
          if (out.length >= MAX) { truncated = true; break; }
          var tag = el.tagName, ty = (el.type || '').toLowerCase(), role = (el.getAttribute('role') || '').toLowerCase();
          var secure = false, value = null, selected = false, kind;
          var ac = (el.getAttribute('autocomplete') || '').toLowerCase();
          if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') {
            secure = vecPayLike(el);
            if (tag === 'SELECT') { var o = el.options[el.selectedIndex]; value = o ? txt(o.text) : ''; }
            else if (ty === 'checkbox' || ty === 'radio') { selected = !!el.checked; }
            else if (!secure && ty !== 'button' && ty !== 'submit' && ty !== 'reset' && ty !== 'image') { value = el.value; }
          } else if (role === 'checkbox' || role === 'switch' || role === 'radio') {
            selected = el.getAttribute('aria-checked') === 'true';
          } else if (role === 'textbox' || role === 'searchbox' || el.isContentEditable) {
            value = txt((el.innerText || '').slice(0, 200));
          } else if (el.getAttribute('aria-selected') === 'true') { selected = true; }
          if (tag === 'A' || role === 'link') kind = 'Link';
          else if (tag === 'BUTTON' || role === 'button' || role === 'menuitem' || tag === 'SUMMARY') kind = (role === 'menuitem' ? 'MenuItem' : 'Button');
          else if (tag === 'INPUT') kind = (ty === 'button' || ty === 'submit' || ty === 'reset' || ty === 'image') ? 'Button' : ty === 'checkbox' ? 'CheckBox' : ty === 'radio' ? 'RadioButton' : ty === 'range' ? 'Slider' : 'TextField';
          else if (tag === 'SELECT') kind = 'PopUpButton';
          else if (tag === 'TEXTAREA') kind = 'TextArea';
          else if (role === 'checkbox' || role === 'switch' || role === 'menuitemcheckbox') kind = 'CheckBox';
          else if (role === 'radio' || role === 'menuitemradio') kind = 'RadioButton';
          else if (role === 'tab') kind = 'Tab';
          else if (role === 'slider') kind = 'Slider';
          else if (role === 'combobox') kind = 'ComboBox';
          else if (role === 'option' || role === 'treeitem') kind = 'MenuItem';
          else kind = 'TextField';
          var id = el.getAttribute('data-vector-id');
          if (!id) { id = 'v' + (++S.n); el.setAttribute('data-vector-id', id); }
          var submit = (tag === 'BUTTON' || (tag === 'INPUT' && (ty === 'submit' || ty === 'image'))) && !!el.form && (el.type === 'submit' || el.type === 'image');
          out.push({id: id, kind: kind, type: ty, label: label(el).slice(0, LABMAX * 3), value: value == null ? null : String(value).slice(0, LABMAX * 2),
                    secure: secure, focused: el === D.activeElement, selected: selected, submit: submit,
                    x: Math.round(r.x * 10) / 10, y: Math.round(r.y * 10) / 10, w: Math.round(r.w * 10) / 10, h: Math.round(r.h * 10) / 10});
        }
        var de = D.documentElement;
        return JSON.stringify({page: S.nonce, url: String(W.location.href).slice(0, 300), title: String(D.title).slice(0, 300),
          iw: W.innerWidth, ih: W.innerHeight, ow: W.outerWidth, oh: W.outerHeight, sx: W.screenX, sy: W.screenY, dpr: W.devicePixelRatio,
          scrollY: Math.round(W.scrollY), pageH: Math.round(de.scrollHeight), truncated: truncated, items: out});
        } catch (e) { return JSON.stringify({error: String(e && e.message || e)}); }
        })(\(maxItems), \(maxLabel))
        """
    }

    /// Operations: click, setValue, focus, scrollIntoView, scrollBy. `json` is the argument object, embedded as a literal.
    static func action(_ json: String) -> String {
        """
        (function(a){
        try {
        \(guardFunctions)
        var S = window.__vecBr, D = document;
        function res(ok, code, msg, extra){ var o = {ok: ok, code: code, msg: msg}; if (extra) for (var k in extra) o[k] = extra[k]; return JSON.stringify(o); }
        if (a.op === 'scrollBy') { window.scrollBy(a.dx || 0, a.dy || 0); return res(true, 'ok', 'scrolled', {scrollY: Math.round(window.scrollY)}); }
        if (!S || S.nonce !== a.page) return res(false, 'stale', 'the page changed since it was read');
        if (!/^v[0-9]+$/.test(a.id)) return res(false, 'bad', 'bad id');
        var el = D.querySelector('[data-vector-id="' + a.id + '"]');
        if (!el || !el.isConnected) return res(false, 'gone', 'the element is no longer on the page');
        var tag = el.tagName, ty = (el.type || '').toLowerCase();
        var loc = window.location;
        var local = vecLocal(loc);
        var lbl = String(el.getAttribute('aria-label') || el.innerText || el.textContent || '').replace(/\\s+/g, ' ').trim().slice(0, 60);
        var denied = vecGuard(loc, el, a.op, lbl, a.guard !== false);
        if (denied) return res(false, 'hard_guard', denied);
        function inView(){ var r = el.getBoundingClientRect(); return r.top >= 0 && r.left >= 0 && r.bottom <= window.innerHeight && r.right <= window.innerWidth; }
        function set(v){
          var proto = tag === 'TEXTAREA' ? HTMLTextAreaElement.prototype : tag === 'SELECT' ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
          var d = Object.getOwnPropertyDescriptor(proto, 'value');
          if (d && d.set) d.set.call(el, v); else el.value = v;
        }
        if (a.op === 'scrollIntoView') { el.scrollIntoView({block: 'center', inline: 'nearest'}); return res(true, 'ok', 'scrolled into view'); }
        if (a.op === 'focus') { if (!inView()) el.scrollIntoView({block: 'center'}); el.focus(); return res(document.activeElement === el, 'ok', 'focused'); }
        if (a.op === 'click') {
          var submit = (tag === 'BUTTON' || (tag === 'INPUT' && (ty === 'submit' || ty === 'image'))) && !!el.form && (el.type === 'submit' || el.type === 'image');
          if (submit && !local && !a.allowSubmit) return res(false, 'needs_confirm', 'this would submit a form on a real site', {submit: true, url: String(loc.href).slice(0, 200)});
          if (!inView()) el.scrollIntoView({block: 'center', inline: 'nearest'});
          var guard = null;
          if (!local && !a.allowSubmit) { guard = function(e){ e.preventDefault(); e.stopImmediatePropagation(); S.blockedSubmit = (S.blockedSubmit || 0) + 1; }; window.addEventListener('submit', guard, true); }
          var blocked0 = S.blockedSubmit || 0;
          try { el.click(); } finally { if (guard) window.removeEventListener('submit', guard, true); }
          if ((S.blockedSubmit || 0) > blocked0) return res(false, 'blocked_submit', 'a form submission triggered by the click was blocked');
          return res(true, 'ok', 'clicked', {submit: submit});
        }
        if (a.op === 'setValue') {
          if (tag === 'SELECT') {
            var want = String(a.value).toLowerCase(), idx = -1;
            for (var i = 0; i < el.options.length; i++) { var o = el.options[i]; if (o.value.toLowerCase() === want || o.text.trim().toLowerCase() === want) { idx = i; break; } }
            if (idx < 0) for (var j = 0; j < el.options.length; j++) { if (el.options[j].text.toLowerCase().indexOf(want) >= 0) { idx = j; break; } }
            if (idx < 0) return res(false, 'no_option', 'no such option');
            el.focus(); el.selectedIndex = idx;
          } else if (tag === 'INPUT' || tag === 'TEXTAREA') {
            if (ty === 'checkbox' || ty === 'radio') { var want2 = /^(1|true|yes|on|checked)$/i.test(String(a.value)); if (el.checked !== want2) el.click(); return res(el.checked === want2, 'ok', 'checked=' + el.checked); }
            el.focus(); set(String(a.value));
          } else if (el.isContentEditable) {
            el.focus(); el.textContent = String(a.value);
          } else return res(false, 'unsupported', 'not an editable element');
          el.dispatchEvent(new Event('input', {bubbles: true}));
          el.dispatchEvent(new Event('change', {bubbles: true}));
          var now = tag === 'SELECT' ? el.options[el.selectedIndex].text : (tag !== 'INPUT' && tag !== 'TEXTAREA') ? el.textContent : el.value;
          return res(true, 'ok', 'value set', {matches: String(now) === String(a.value) || tag === 'SELECT'});
        }
        return res(false, 'bad', 'unknown op');
        } catch (e) { return JSON.stringify({ok: false, code: 'error', msg: String(e && e.message || e)}); }
        })(\(json))
        """
    }
}
