/* Landing page behaviour.
 *
 * Everything on the page is rendered by the server and readable without this
 * file: the code panels are all visible, the guide cards are all listed, and
 * the warmup chart labels every rung. This script only narrows what is already
 * there — picks one code panel, filters the guide list, highlights one rung —
 * and adds the two things that need a browser: copying to the clipboard, and
 * actually calling /health.
 */
(function () {
  "use strict";

  function el(selector, root) {
    return (root || document).querySelector(selector);
  }

  function all(selector, root) {
    return Array.prototype.slice.call((root || document).querySelectorAll(selector));
  }

  /* -- copy to clipboard -------------------------------------------------- */

  // The buttons ship hidden, because a copy button that cannot copy is worse
  // than no button. This is what reveals them.
  function wireCopyButtons() {
    all("[data-copy]").forEach(function (button) {
      if (!navigator.clipboard) return;

      button.hidden = false;
      button.addEventListener("click", function () {
        var source = el(button.getAttribute("data-copy"));
        if (!source) return;

        var text = source.getAttribute("data-clipboard") || source.textContent;

        navigator.clipboard.writeText(text.trim()).then(
          function () {
            flash(button, button.getAttribute("data-copied") || "Copied");
          },
          function () {
            flash(button, "Press ⌘C");
          }
        );
      });
    });
  }

  function flash(button, message) {
    if (button.dataset.restoring) return;

    var original = button.textContent;
    button.dataset.restoring = "1";
    button.textContent = message;

    window.setTimeout(function () {
      button.textContent = original;
      delete button.dataset.restoring;
    }, 1600);
  }

  /* -- the code workbench ------------------------------------------------- */

  function wireWorkbench() {
    var tabs = all(".wb-tab");
    var panels = all("[data-panel]");
    if (tabs.length === 0 || panels.length === 0) return;

    function show(name) {
      tabs.forEach(function (tab) {
        tab.setAttribute("aria-selected", String(tab.getAttribute("data-tab") === name));
      });

      panels.forEach(function (panel) {
        panel.hidden = panel.getAttribute("data-panel") !== name;
      });
    }

    tabs.forEach(function (tab) {
      tab.addEventListener("click", function () {
        show(tab.getAttribute("data-tab"));
      });

      // Arrow keys move along a tablist; it is the one keyboard convention a
      // tab strip is expected to honour.
      tab.addEventListener("keydown", function (event) {
        var step = event.key === "ArrowRight" ? 1 : event.key === "ArrowLeft" ? -1 : 0;
        if (step === 0) return;

        event.preventDefault();
        var next = tabs[(tabs.indexOf(tab) + step + tabs.length) % tabs.length];
        next.focus();
        show(next.getAttribute("data-tab"));
      });
    });

    show(tabs[0].getAttribute("data-tab"));
  }

  /* -- the /health probe -------------------------------------------------- */

  // Measured, not decorated. The figure it prints is the round trip this
  // browser just made, which is the only latency claim worth putting on a page.
  //
  // The probe is a link to /health in the markup, so with no JavaScript and no
  // fetch it still does the useful thing: it opens the health check.
  function wireHealthProbe() {
    var probe = el("#health-probe");
    if (!probe || !window.fetch) return;

    var reading = el(".reading", probe);
    var busy = false;

    probe.addEventListener("click", function (event) {
      event.preventDefault();
      if (busy) return;

      busy = true;
      probe.setAttribute("data-state", "probing");
      reading.textContent = "…";

      var started = performance.now();

      fetch("/health", { headers: { accept: "application/json" }, cache: "no-store" })
        .then(function (response) {
          var ms = Math.round(performance.now() - started);
          probe.setAttribute("data-state", response.ok ? "up" : "down");
          reading.textContent = response.status + " · " + ms + "ms";
        })
        .catch(function () {
          probe.setAttribute("data-state", "down");
          reading.textContent = "unreachable";
        })
        .then(function () {
          busy = false;
        });
    });
  }

  /* -- the warmup ladder -------------------------------------------------- */

  function wireLadder() {
    var buttons = all(".rung");
    var detail = el("#ladder-detail");
    if (buttons.length === 0 || !detail) return;

    function select(button) {
      buttons.forEach(function (other) {
        other.setAttribute("aria-pressed", String(other === button));
      });

      all("[data-bar]").forEach(function (bar) {
        var current = bar.getAttribute("data-bar") === button.getAttribute("data-rung");
        bar.setAttribute("fill", current ? "#059669" : "#cbd5e1");
      });

      detail.textContent = button.getAttribute("data-detail");
    }

    buttons.forEach(function (button) {
      button.addEventListener("click", function () {
        select(button);
      });
    });
  }

  /* -- the guide index ---------------------------------------------------- */

  function wireGuides() {
    var cards = all(".guide");
    var filters = all(".filter");
    var search = el("#guides-search");
    var empty = el("#guides-empty");
    var reset = el("#guides-reset");
    if (cards.length === 0) return;

    var category = "all";
    var query = "";

    function apply() {
      var shown = 0;

      cards.forEach(function (card) {
        var matchesCategory =
          category === "all" || card.getAttribute("data-category") === category;

        var matchesQuery =
          query === "" || card.getAttribute("data-haystack").indexOf(query) !== -1;

        var visible = matchesCategory && matchesQuery;
        card.hidden = !visible;
        if (visible) shown += 1;
      });

      if (empty) empty.hidden = shown !== 0;
    }

    filters.forEach(function (filter) {
      filter.addEventListener("click", function () {
        category = filter.getAttribute("data-category");

        filters.forEach(function (other) {
          other.setAttribute("aria-pressed", String(other === filter));
        });

        apply();
      });
    });

    if (search) {
      search.addEventListener("input", function () {
        query = search.value.trim().toLowerCase();
        apply();
      });
    }

    if (reset) {
      reset.addEventListener("click", function () {
        category = "all";
        query = "";
        if (search) search.value = "";

        filters.forEach(function (other) {
          other.setAttribute("aria-pressed", String(other.getAttribute("data-category") === "all"));
        });

        apply();
      });
    }
  }

  function start() {
    wireCopyButtons();
    wireWorkbench();
    wireHealthProbe();
    wireLadder();
    wireGuides();
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", start);
  } else {
    start();
  }
})();
