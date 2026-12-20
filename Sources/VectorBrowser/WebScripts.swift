import Foundation

/// Page scripts for the web_ actions (WebActions). One script, one `op` per call; returns a JSON string.
/// Elements are searched in the document, its open shadow roots and its same-origin iframes.
enum WebScripts {
    /// `json` is the argument object, embedded as a literal (already escaped by the caller).
    static func op(_ json: String) -> String {
        #"""
        (function(a){
        try {
        \#(BrowserScripts.guardFunctions)
        var W = window, D = document;
        var S = W.__vecBr || (W.__vecBr = {nonce: Math.random().toString(36).slice(2, 10), n: 0});
        S.w = S.w || 0;
        function res(o){ return JSON.stringify(o); }
        function txt(s){ return (s == null ? '' : String(s)).replace(/\s+/g, ' ').trim(); }
        function norm(s){ return txt(s).toLowerCase().replace(/[^\p{L}\p{N} ]+/gu, ' ').replace(/\s+/g, ' ').trim(); }
        var ROOTS = null;
        function roots(){
          if (ROOTS) return ROOTS;
          var out = [];
          function shadows(r){ var all = r.querySelectorAll('*'); for (var i = 0; i < all.length && out.length < 80; i++) { var s = all[i].shadowRoot; if (s) { out.push(s); shadows(s); } } }
          function doc(d){
            if (!d || out.length >= 80) return;
            out.push(d); shadows(d);
            var fr = d.querySelectorAll('iframe,frame');
            for (var i = 0; i < fr.length; i++) { try { var c = fr[i].contentDocument; if (c && c.documentElement) doc(c); } catch (e) {} }
          }
          doc(D); ROOTS = out; return out;
        }
        function qsa(sel){ var r = roots(), o = []; for (var i = 0; i < r.length; i++) { var l = r[i].querySelectorAll(sel); for (var j = 0; j < l.length; j++) o.push(l[j]); } return o; }
        function byId(id){ var r = roots(); for (var i = 0; i < r.length; i++) { var e = r[i].querySelector('[data-vector-wid="' + id + '"]'); if (e) return e; } return null; }
        function vis(el){
          var r = el.getBoundingClientRect(); if (r.width < 1 || r.height < 1) return false;
          var cs = (el.ownerDocument.defaultView || W).getComputedStyle(el);
          return cs.visibility !== 'hidden' && cs.display !== 'none' && parseFloat(cs.opacity) !== 0 && !el.closest('[hidden],[inert]');
        }
        function inView(el){ var r = el.getBoundingClientRect(), v = el.ownerDocument.defaultView || W; return r.bottom > 0 && r.top < v.innerHeight && r.right > 0 && r.left < v.innerWidth; }
        function rootOf(el){ var n = el.getRootNode ? el.getRootNode() : el.ownerDocument; return n && n.getElementById ? n : el.ownerDocument; }
        function labelOf(el){
          var t = txt(el.getAttribute('aria-label')); if (t) return t;
          var lb = el.getAttribute('aria-labelledby');
          if (lb) { var R = rootOf(el); t = txt(lb.split(/\s+/).map(function(i){ var e = R.getElementById(i); return e ? e.textContent : ''; }).join(' ')); if (t) return t; }
          var tag = el.tagName, ty = String(el.type || '').toLowerCase();
          if (tag === 'INPUT' && (ty === 'button' || ty === 'submit' || ty === 'reset')) return txt(el.value) || ty;
          if (tag === 'INPUT' && ty === 'image') return txt(el.alt) || txt(el.title);
          if (el.labels && el.labels.length) { t = txt(Array.prototype.map.call(el.labels, function(l){ return l.textContent; }).join(' ')); if (t) return t; }
          if (tag !== 'INPUT' && tag !== 'TEXTAREA' && tag !== 'SELECT') {
            t = txt((el.innerText || el.textContent || '').slice(0, 300)); if (t) return t;
            var im = el.querySelector && el.querySelector('img[alt]'); if (im && txt(im.alt)) return txt(im.alt);
          }
          var cl = el.closest && el.closest('label'); if (cl) { t = txt(cl.textContent); if (t) return t; }
          return txt(el.getAttribute('placeholder')) || txt(el.title) || txt(el.getAttribute('name')) || txt(el.id) || '';
        }
        function fieldText(el){ return [labelOf(el), el.getAttribute('placeholder'), el.getAttribute('name'), el.id, el.title].join(' '); }
        function score(label, want){
          var l = norm(label); if (!l || !want) return 0;
          if (l === want) return 100;
          if (l.indexOf(want) === 0) return 80;
          if ((' ' + l + ' ').indexOf(' ' + want + ' ') >= 0) return 60;
          if (l.indexOf(want) >= 0) return 40;
          if (l.length >= 3 && want.indexOf(l) >= 0) return 20;
          return 0;
        }
        function best(list, labelFn, want){
          var top = null, ts = 0;
          for (var i = 0; i < list.length; i++) {
            var el = list[i]; if (!vis(el)) continue;
            var s = score(labelFn(el), want); if (!s) continue;
            if (inView(el)) s += 5;
            s -= Math.min(10, norm(labelFn(el)).length / 30);
            if (s > ts) { ts = s; top = el; }
          }
          return top;
        }
        function stamp(el){ var id = el.getAttribute('data-vector-wid'); if (!id) { id = 'w' + (++S.w); el.setAttribute('data-vector-wid', id); } return id; }
        function isSubmit(el){ var tag = el.tagName, ty = String(el.type || '').toLowerCase(); return (tag === 'BUTTON' || (tag === 'INPUT' && (ty === 'submit' || ty === 'image'))) && !!el.form && (ty === 'submit' || ty === 'image'); }
        function editable(el){
          var tag = el.tagName, ty = String(el.type || 'text').toLowerCase();
          if (el.disabled || el.readOnly) return false;
          if (tag === 'TEXTAREA') return true;
          if (tag === 'INPUT') return ['text', 'search', 'email', 'url', 'tel', 'number', 'password', ''].indexOf(ty) >= 0;
          return el.isContentEditable || /^(textbox|searchbox|combobox)$/.test(String(el.getAttribute('role') || ''));
        }
        function deepActive(){ var e = D.activeElement; while (e) { if (e.shadowRoot && e.shadowRoot.activeElement) e = e.shadowRoot.activeElement; else if (e.contentDocument && e.contentDocument.activeElement) { try { e = e.contentDocument.activeElement; } catch (x) { break; } } else break; } return e; }
        function mouse(el, type){ var v = el.ownerDocument.defaultView || W; var E = type.indexOf('pointer') === 0 && v.PointerEvent ? v.PointerEvent : v.MouseEvent; el.dispatchEvent(new E(type, {bubbles: true, cancelable: true, composed: true, view: v, button: 0})); }
        function key(el, type){
          var v = el.ownerDocument.defaultView || W;
          var e = new v.KeyboardEvent(type, {key: 'Enter', code: 'Enter', bubbles: true, cancelable: true, composed: true});
          try { Object.defineProperty(e, 'keyCode', {get: function(){ return 13; }}); Object.defineProperty(e, 'which', {get: function(){ return 13; }}); } catch (x) {}
          return el.dispatchEvent(e);
        }
        function setNative(el, v){
          var p = Object.getPrototypeOf(el), d = null;
          while (p && !(d = Object.getOwnPropertyDescriptor(p, 'value'))) p = Object.getPrototypeOf(p);
          if (d && d.set) d.set.call(el, v); else el.value = v;
        }
        function fire(el, type){ var v = el.ownerDocument.defaultView || W; var e; try { e = new v.InputEvent(type, {bubbles: true, composed: true, inputType: 'insertText', data: String(a.text || a.value || '')}); } catch (x) { e = new v.Event(type, {bubbles: true}); } el.dispatchEvent(e); }
        function page(){ return {url: String(location.href).slice(0, 400), title: String(D.title).slice(0, 200)}; }
        var local = vecLocal(location), guardOn = a.guard !== false;
        var want = norm(a.text || a.value || '');

        if (a.op === 'navstate') return res({same: W.__vecNav === a.token, rs: D.readyState, url: String(location.href).slice(0, 400), title: String(D.title).slice(0, 200)});
        if (a.token) W.__vecNav = a.token;
        if (a.op === 'mark') return res({ok: true});

        if (a.op === 'nav') {
          var how = a.how;
          setTimeout(function(){ if (how === 'back') history.back(); else if (how === 'forward') history.forward(); else location.reload(); }, 0);
          return res({ok: true});
        }

        if (a.op === 'resolve') {
          var C = 'a[href],button,input[type=submit],input[type=button],input[type=reset],input[type=image],summary,[role=button],[role=link],[role=tab],[role=menuitem],[role=option],[role=checkbox],[role=radio],[role=switch],label,[onclick]';
          var el = best(qsa(C), labelOf, want);
          if (!el) {
            var seen = [], all = qsa('a[href],button,[role=button],input[type=submit]');
            for (var i = 0; i < all.length && seen.length < 12; i++) { if (vis(all[i]) && inView(all[i])) { var l = labelOf(all[i]).slice(0, 40); if (l && seen.indexOf(l) < 0) seen.push(l); } }
            return res({ok: false, code: 'none', visible: seen});
          }
          var tag = el.tagName, href = tag === 'A' ? String(el.href || '') : '';
          var here = String(location.href).split('#')[0];
          return res({ok: true, id: stamp(el), page: S.nonce, tag: tag, role: String(el.getAttribute('role') || ''), label: labelOf(el).slice(0, 120),
                      href: href.slice(0, 600), target: String(el.getAttribute('target') || ''), submit: isSubmit(el), form: !!(el.form || el.closest('form')),
                      pay: vecPayLike(el), sameDoc: !!href && href.split('#')[0] === here});
        }

        if (a.op === 'activate') {
          if (S.nonce !== a.page) return res({ok: false, msg: 'the page changed; try again'});
          var el = byId(a.id); if (!el) return res({ok: false, msg: 'the element is gone; try again'});
          if (vecPayLike(el)) return res({ok: false, msg: 'hard guard: password and payment fields are never touched'});
          if (!local && guardOn) return res({ok: false, msg: 'hard guard: this page is read-only'});
          if (!inView(el)) el.scrollIntoView({block: 'center', inline: 'nearest'});
          mouse(el, 'pointerdown'); mouse(el, 'mousedown'); mouse(el, 'pointerup'); mouse(el, 'mouseup');
          if (el.focus) el.focus();
          el.click();
          return res({ok: true});
        }

        if (a.op === 'type') {
          var el = null, F = 'input,textarea,[contenteditable=""],[contenteditable=true],[role=textbox],[role=searchbox],[role=combobox]';
          var fields = qsa(F).filter(function(e){ return editable(e) && vis(e); });
          if (a.field) el = best(fields, fieldText, norm(a.field));
          if (!el) { var ae = deepActive(); if (ae && editable(ae)) el = ae; }
          if (!el && !a.field) {
            var sq = qsa('input[type=search],[role=searchbox],input[name=q],input[name=search],input[name*=search i],input[placeholder*=search i],input[aria-label*=search i]');
            for (var i = 0; i < sq.length && !el; i++) if (editable(sq[i]) && vis(sq[i])) el = sq[i];
          }
          if (!el && !a.field) el = fields[0] || null;
          if (!el) return res({ok: false, msg: a.field ? 'no field like "' + String(a.field).slice(0, 40) + '" on the page' : 'no text field on the page'});
          if (vecPayLike(el)) return res({ok: false, msg: 'hard guard: password and payment fields are never touched'});
          if (!local && guardOn) return res({ok: false, msg: 'hard guard: this page is read-only'});
          if (!inView(el)) el.scrollIntoView({block: 'center'});
          el.focus();
          var text = String(a.text || '');
          if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') {
            setNative(el, text); fire(el, 'input'); el.dispatchEvent(new (el.ownerDocument.defaultView || W).Event('change', {bubbles: true}));
          } else {
            var doc = el.ownerDocument, sel = doc.getSelection(), rg = doc.createRange();
            rg.selectNodeContents(el); sel.removeAllRanges(); sel.addRange(rg);
            if (!doc.execCommand('insertText', false, text)) { el.textContent = text; fire(el, 'input'); }
          }
          var now = (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') ? el.value : txt(el.innerText);
          var submitted = false, nav = false;
          if (a.submit) {
            var ok1 = key(el, 'keydown'), ok2 = key(el, 'keypress');
            var form = el.form || (el.closest && el.closest('form'));
            if (ok1 && ok2 && form) { nav = true; submitted = true; if (form.requestSubmit) form.requestSubmit(); else form.submit(); }
            else submitted = true;
            key(el, 'keyup');
          }
          return res({ok: true, label: labelOf(el).slice(0, 60), matches: now === text || txt(now) === txt(text), submitted: submitted, nav: nav});
        }

        if (a.op === 'select') {
          var fieldWant = norm(a.field || ''), onOff = /^(on|off|yes|no|true|false|checked|unchecked|tick|untick|ticked|unticked|check|uncheck)$/.test(want);
          var turnOn = !/^(off|no|false|unchecked|untick|unticked|uncheck)$/.test(want);
          function optIndex(s){
            for (var i = 0; i < s.options.length; i++) { var o = s.options[i]; if (norm(o.text) === want || norm(o.value) === want) return i; }
            for (var j = 0; j < s.options.length; j++) if (norm(s.options[j].text).indexOf(want) >= 0) return j;
            return -1;
          }
          var sels = qsa('select').filter(function(s){ return vis(s) && !s.disabled; }), sel = null, idx = -1;
          if (fieldWant) { sel = best(sels, fieldText, fieldWant); if (sel) idx = optIndex(sel); if (idx < 0) sel = null; }
          if (!sel && !onOff) for (var i = 0; i < sels.length && !sel; i++) { var k = optIndex(sels[i]); if (k >= 0) { sel = sels[i]; idx = k; } }
          if (sel) {
            if (vecPayLike(sel)) return res({ok: false, msg: 'hard guard: payment fields are never touched'});
            if (!local && guardOn) return res({ok: false, msg: 'hard guard: this page is read-only'});
            sel.focus(); sel.selectedIndex = idx;
            var V = sel.ownerDocument.defaultView || W;
            sel.dispatchEvent(new V.Event('input', {bubbles: true})); sel.dispatchEvent(new V.Event('change', {bubbles: true}));
            return res({ok: true, msg: 'Chose "' + txt(sel.options[idx].text).slice(0, 60) + '" in ' + (labelOf(sel).slice(0, 40) || 'the dropdown')});
          }
          var boxes = qsa('input[type=checkbox],input[type=radio],[role=checkbox],[role=radio],[role=switch]');
          var vis2 = boxes.filter(function(b){ return vis(b) || (b.labels && b.labels.length && vis(b.labels[0])); });
          function boxLabel(b){ return labelOf(b); }
          var box = null;
          if (fieldWant && !onOff) {
            var grp = vis2.filter(function(b){ var fs = b.closest('fieldset'), lg = fs && fs.querySelector('legend'); return score([lg ? lg.textContent : '', b.name].join(' '), fieldWant) > 0; });
            box = best(grp.length ? grp : vis2, boxLabel, want) || null;
            if (!box) box = best(vis2, boxLabel, fieldWant);
          } else box = best(vis2, boxLabel, fieldWant && onOff ? fieldWant : want);
          if (!box) return res({ok: false, msg: 'no dropdown option, checkbox or radio button like "' + String(a.value || '').slice(0, 40) + '"'});
          if (!local && guardOn) return res({ok: false, msg: 'hard guard: this page is read-only'});
          var isRadio = box.type === 'radio' || box.getAttribute('role') === 'radio';
          var state = function(){ return box.tagName === 'INPUT' ? box.checked : box.getAttribute('aria-checked') === 'true'; };
          var goal = isRadio ? true : (onOff ? turnOn : true);
          if (state() !== goal) box.click();
          return res({ok: state() === goal, msg: (isRadio ? 'Picked "' : (goal ? 'Ticked "' : 'Unticked "')) + labelOf(box).slice(0, 60) + '"'});
        }

        if (a.op === 'scroll') {
          var dir = a.direction || 'down', area = norm(a.area || '');
          function scrollable(e){ var cs = (e.ownerDocument.defaultView || W).getComputedStyle(e); return /(auto|scroll|overlay)/.test(cs.overflowY) && e.scrollHeight > e.clientHeight + 4; }
          var boxes = qsa('*').filter(function(e){ return e !== D.documentElement && e !== D.body && scrollable(e) && vis(e); });
          var el = null;
          if (area) el = best(boxes, function(e){ var h = e.querySelector('h1,h2,h3,h4,legend,[role=heading]'); return [e.getAttribute('aria-label'), e.id, String(e.className || ''), h ? h.textContent : '', (e.innerText || '').slice(0, 80)].join(' '); }, area);
          var se = D.scrollingElement || D.documentElement;
          if (!el && !area && se.scrollHeight <= se.clientHeight + 4) { var big = 0; boxes.forEach(function(e){ var r = e.getBoundingClientRect(), s = r.width * r.height; if (s > big) { big = s; el = e; } }); }
          if (area && !el) return res({ok: false, msg: 'no scrollable area like "' + String(a.area).slice(0, 40) + '"'});
          var t = el || se, h = el ? el.clientHeight : W.innerHeight, before = t.scrollTop;
          var to = dir === 'top' ? 0 : dir === 'bottom' ? t.scrollHeight : before + (dir === 'up' ? -1 : 1) * Math.round(h * 0.85);
          if (el) el.scrollTop = to; else W.scrollTo(W.scrollX, to);
          var after = t.scrollTop, max = t.scrollHeight - t.clientHeight;
          var what = el ? (labelOf(el).slice(0, 40) || 'the inner area') : 'the page';
          if (Math.abs(after - before) < 2) return res({ok: true, msg: what + ' is already at the ' + (dir === 'up' || dir === 'top' ? 'top' : 'bottom')});
          return res({ok: true, msg: 'Scrolled ' + what + ' ' + dir + ' (' + Math.round(100 * after / Math.max(1, max)) + '% down)'});
        }

        if (a.op === 'find') {
          var q = txt(a.text).toLowerCase(); if (!q) return res({ok: false, msg: 'nothing to find'});
          var st = W.__vecFind; if (!st || st.q !== q) st = W.__vecFind = {q: q, i: -1};
          var hits = [], r = roots();
          for (var ri = 0; ri < r.length && hits.length < 500; ri++) {
            var doc = r[ri].ownerDocument || r[ri];
            var tw = doc.createTreeWalker(r[ri], NodeFilter.SHOW_TEXT, null);
            for (var n = tw.nextNode(); n && hits.length < 500; n = tw.nextNode()) {
              var p = n.parentElement; if (!p || /^(SCRIPT|STYLE|NOSCRIPT|TEMPLATE)$/.test(p.tagName) || !p.getClientRects().length) continue;
              var s = n.nodeValue.toLowerCase(), k = s.indexOf(q);
              while (k >= 0 && hits.length < 500) { hits.push([n, k]); k = s.indexOf(q, k + q.length); }
            }
          }
          if (!hits.length) return res({ok: true, count: 0, msg: 'not found on the page'});
          st.i = (st.i + 1) % hits.length;
          var h = hits[st.i], node = h[0], d2 = node.ownerDocument, rg = d2.createRange();
          rg.setStart(node, h[1]); rg.setEnd(node, h[1] + q.length);
          var sl = d2.getSelection(); sl.removeAllRanges(); sl.addRange(rg);
          node.parentElement.scrollIntoView({block: 'center'});
          var v = node.nodeValue, from = Math.max(0, h[1] - 60);
          return res({ok: true, count: hits.length, index: st.i + 1, snippet: txt(v.slice(from, h[1] + q.length + 60))});
        }

        if (a.op === 'read') {
          var root = D.querySelector('main,[role=main],article,#content,#main') || D.body;
          var text = String(root.innerText || '');
          var r = roots();
          for (var i = 1; i < r.length; i++) {
            var more = r[i].body ? String(r[i].body.innerText || '') : txt(r[i].textContent || '');
            if (more && text.indexOf(more.slice(0, 40)) < 0) text += '\n' + more;
          }
          var lines = text.split('\n').map(txt).filter(function(l){ return l.length > 1; });
          var md = D.querySelector('meta[name=description]');
          return res({ok: true, title: String(D.title).slice(0, 200), url: String(location.href).slice(0, 400),
                      description: md ? txt(md.content).slice(0, 300) : '', total: text.length, lines: lines.slice(0, 1500)});
        }
        return res({ok: false, msg: 'unknown op'});
        } catch (e) { return JSON.stringify({ok: false, msg: 'page script error: ' + String(e && e.message || e)}); }
        })(\#(json))
        """#
    }
}
