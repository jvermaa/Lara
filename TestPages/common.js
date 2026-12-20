// Shared state for the Vector exit-test pages. Nothing here talks to the network.
window.vs = window.vs || {};
function vectorState() {
  var s = Object.assign({}, window.vs);
  s.page = location.pathname.split('/').pop();
  s.hash = location.hash;
  s.scrollY = Math.round(window.scrollY);
  try { s.visitedPricing = sessionStorage.getItem('visitedPricing') === '1'; } catch (e) { s.visitedPricing = false; }
  document.querySelectorAll('input, select, textarea').forEach(function (el) {
    if (!el.id) return;
    s[el.id] = (el.type === 'checkbox' || el.type === 'radio') ? el.checked : el.value;
  });
  return JSON.stringify(s);
}
function setStatus(t) { var el = document.getElementById('status'); if (el) el.textContent = t; }
