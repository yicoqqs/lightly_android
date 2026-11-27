(() => {
    if (window.top !== window || window.__lightlyAds) return;

    const marker = 'data-lightly-ad';
    const marked = '[' + marker + ']';
    const basic = [
        '.adsbygoogle', '[data-ad-client]', '[data-ad-slot]', '[data-ad-unit]',
        '[data-ad-placement]', '[data-ad-status="unfilled"]', '[data-ad-container]', '[data-sponsored="true"]',
        '[aria-label="广告"]', '[aria-label="廣告"]', '[aria-label="Advertisement" i]',
        '.ad-container', '.ad-banner', '.ad-overlay', '.floating-ad',
        '.ad-slot', '.ad-placeholder', '.ad-popup', '.ad-modal', '.advertisement',
        'iframe[title="Advertisement" i]', 'iframe[title="广告"]',
        '.ads-container', '#ad-banner', '#ad-overlay', marked,
    ];
    const promotionSelectors = [
        'section.section-banner',
        '.photo-header-content',
        '.photo-header-content + .text-grid',
        '#body_download_down',
        '.glb-video-btn:has(.runAppHome)',
    ];
    const promotionHomeSelectors = [
        '.default1_dialog', '.default2_dialog',
        '.default_toast:has(.toast-close + a[target="_blank"] img)',
        '.default_dialog:has(.close_default_dialog + img + p)',
    ];
    const promotionHome = ['', '/', '/index/home.html'].includes(location.pathname);
    let promotionSite = false;
    const seniuSelectors = [
        '#a_header_banner', '#a_header_banner + div:has(#a_icons):has(#a_texts)', '#a_icons', '#a_texts',
        '.a_home-list-banner', '.a_list_head_tags', '#a_footer_banner', '#a_bottom_fixed',
        '#a_navYuepao', '#a_navChunyao', '#a_aituoyi', '#a_player_banner1', '#player > .startad',
        '.vod-item:has(> span.downurl[aid])',
        '.layui-m-layer:has(.abk-item[aid])', '.layui-layer:has(.abk-item[aid])',
    ];
    let seniuSite = false;
    const style = document.createElement('style');
    const protectedContent = 'main, nav, video, audio, form, input, select, textarea, h1, [role="navigation"], [contenteditable="true"]';
    const cards = 'article, aside, li, [role="listitem"], [data-card], .card, .feed-card, .sponsored-card';
    const labels = 'small, [data-ad-label], [class*="badge" i], [class*="label" i], [class*="ad-tag" i]';
    const adLabel = /^(?:广告|廣告|推广|推廣|赞助|贊助|商业推广|赞助内容|sponsored|advertisement|promoted)$/i;
    const adFrameHosts = ['googlesyndication.com', 'doubleclick.net', 'cpro.baidu.com', 'pos.baidu.com'];
    let enabled = false;
    let generic = false;
    let appliedCss;
    let observer;
    let timer;
    let picker;

    function preparePromotionPage(domains, disabled) {
        const host = location.hostname.toLowerCase().replace(/\.$/, '');
        promotionSite = domains.some(domain => host === domain || host.endsWith('.' + domain));
        if (promotionSite && promotionHome && !disabled.includes(host) && !('notice_html' in window)) {
            // This homepage uses this variable only for its startup promotion.
            Object.defineProperty(window, 'notice_html', {configurable: true, get: () => '', set() {}});
        }
    }

    function prepareSeniuPage(origin, active) {
        seniuSite = location.origin === origin;
        if (!seniuSite || !active || 'siteData' in window) return;
        let siteData;
        // The site keeps navigation and playback metadata separate from its ad lists.
        Object.defineProperty(window, 'siteData', {
            configurable: true,
            get: () => siteData,
            set(value) {
                const ads = value?.ads;
                if (ads && typeof ads === 'object' && !Array.isArray(ads)) {
                    const filtered = Object.fromEntries(Object.entries(ads)
                        .map(([key, items]) => [key, Array.isArray(items) ? [] : items]));
                    siteData = {...value, ads: filtered};
                } else {
                    siteData = value;
                }
            },
        });
    }

    function promotionLayout() {
        return promotionSite || Boolean(document.querySelector('.maomi-content') &&
            document.querySelector('script[src="/bodylist.js"]') &&
            document.querySelector('script[src="/assets/js/common/discor.js"]'));
    }

    function safeContainer(element) {
        return element !== document.body && element !== document.documentElement &&
            !element.matches(protectedContent) && !element.querySelector(protectedContent);
    }

    function findPromotion(evidence) {
        const previous = evidence.closest(marked);
        let element = evidence;
        for (let depth = 0; element && depth < 5; depth++, element = element.parentElement) {
            if (!safeContainer(element)) break;
            if (element !== previous) {
                const rect = element.getBoundingClientRect();
                if (rect.width < 1 || rect.height < 1) continue;
                if (rect.height > Math.min(innerHeight * 0.8, 480)) break;
            }
            const position = getComputedStyle(element).position;
            if (element.matches('[role="dialog"], aside') || position === 'fixed' || position === 'sticky' ||
                (element.matches(cards) && element.querySelector('a[href], img, iframe'))) {
                return element;
            }
        }
        if (evidence.matches('a[rel~="sponsored" i], iframe[src]') && safeContainer(evidence)) {
            return evidence;
        }
        return null;
    }

    function isPromotionRedirect(link) {
        try {
            const redirect = new URL(link.href);
            if (redirect.origin !== location.origin || redirect.pathname !== '/redirect302') return false;
            const target = new URL(atob(redirect.searchParams.get('u') || ''));
            return /^(http|https):$/.test(target.protocol) && target.origin !== location.origin;
        } catch (_) {
            return false;
        }
    }

    function collectPromotionLinks(promotions) {
        if (!promotionHome || !promotionLayout()) return;
        for (const row of document.querySelectorAll('.menu-common .menu-row-item')) {
            const links = [...row.querySelectorAll('li.item > a')];
            const removed = links.filter(link => link.target === '_blank' && isPromotionRedirect(link));
            if (removed.length && removed.length === links.length) promotions.add(row);
            else for (const link of removed) promotions.add(link.parentElement);
        }
    }

    // Cosmetic filtering needs an ad label, a sponsored link, or a known ad frame.
    function inspect() {
        timer = undefined;
        if (!generic || !document.body) return;
        const promotions = new Set();
        function collect(evidence) {
            const element = findPromotion(evidence);
            if (element) promotions.add(element);
        }
        const badges = document.querySelectorAll(labels);
        for (let i = 0; i < Math.min(badges.length, 600); i++) {
            const badge = badges[i];
            if (badge.childElementCount > 1) continue;
            const text = (badge.getAttribute('data-ad-label') || badge.textContent).trim();
            if (text.length <= 28 && adLabel.test(text)) collect(badge);
        }
        const sources = document.querySelectorAll('a[rel~="sponsored" i], iframe[src]');
        for (let i = 0; i < Math.min(sources.length, 200); i++) {
            const source = sources[i];
            if (source.localName === 'a') {
                collect(source);
            } else {
                try {
                    const host = new URL(source.src).hostname;
                    if (adFrameHosts.some(domain => host === domain || host.endsWith('.' + domain))) {
                        collect(source);
                    }
                } catch (_) {}
            }
        }
        collectPromotionLinks(promotions);
        document.querySelectorAll(marked).forEach(element => {
            if (!promotions.has(element)) element.removeAttribute(marker);
        });
        promotions.forEach(element => {
            if (!element.hasAttribute(marker)) element.setAttribute(marker, '');
        });
    }

    function schedule() {
        if (generic && timer === undefined) timer = setTimeout(inspect, 180);
    }

    function configure(active, rules = '', automatic = active, allowGeneric = automatic) {
        enabled = active;
        generic = active && allowGeneric;
        if (!generic && observer) {
            observer.disconnect();
            observer = undefined;
            clearTimeout(timer);
            timer = undefined;
            document.removeEventListener('load', schedule, true);
            document.querySelectorAll(marked).forEach(node => node.removeAttribute(marker));
        }
        if (!active) {
            style.remove();
            appliedCss = undefined;
            endPicking();
            return;
        }
        const root = document.head || document.documentElement;
        if (!root) return;
        if (!style.isConnected) root.appendChild(style);
        const siteSelectors = automatic && promotionLayout()
            ? promotionSelectors.concat(promotionHome ? promotionHomeSelectors : []) : [];
        if (automatic && seniuSite) siteSelectors.push(...seniuSelectors);
        const css = (generic ? basic : []).concat(siteSelectors, rules.split('\n').filter(Boolean))
            .map(selector => selector + '{display:none!important}').join('\n');
        if (appliedCss !== css) {
            appliedCss = css;
            style.textContent = css;
        }
        if (generic && !observer) {
            const attributes = ['rel', 'src', 'data-ad-label'];
            if (promotionHome && promotionLayout()) attributes.push('href');
            observer = new MutationObserver(schedule);
            observer.observe(document.documentElement, {
                childList: true, subtree: true, characterData: true,
                attributeFilter: attributes,
            });
            document.addEventListener('load', schedule, true);
        }
        schedule();
    }

    function selectorFor(element) {
        const segments = [];
        while (element && element !== document.body && segments.length < 12) {
            if (element.id && element.id.length < 80) {
                const id = '#' + CSS.escape(element.id);
                if (document.querySelectorAll(id).length === 1) {
                    segments.unshift(id);
                    return segments.join(' > ');
                }
            }
            const tag = element.localName;
            let position = 1;
            for (let sibling = element.previousElementSibling; sibling; sibling = sibling.previousElementSibling) {
                if (sibling.localName === tag) position++;
            }
            segments.unshift(`${CSS.escape(tag)}:nth-of-type(${position})`);
            element = element.parentElement;
        }
        return element === document.body ? `body > ${segments.join(' > ')}` : null;
    }

    function endPicking() {
        if (picker) picker.abort();
        picker = undefined;
    }

    function beginPicking(token) {
        if (!enabled || !document.body || !window.LightlyAdSelection) return;
        endPicking();
        const controller = new AbortController();
        picker = controller;
        const {signal} = controller;
        const panel = document.createElement('div');
        panel.style.cssText = 'all:initial!important;position:fixed!important;left:12px!important;right:12px!important;bottom:12px!important;z-index:2147483647!important';
        const shadow = panel.attachShadow({mode: 'closed'});
        const highlight = document.createElement('div');
        highlight.style.cssText = 'all:initial!important;position:fixed!important;z-index:2147483646!important;pointer-events:none!important;outline:2px solid #00a58d!important;background:#00776344!important;display:none!important';
        shadow.innerHTML = '<style>div{font:14px system-ui;color:#fff;display:flex;align-items:center;justify-content:center;gap:7px;flex-wrap:wrap;padding:9px;background:#173c36;border-radius:12px}button{font:inherit;border:0;border-radius:8px;padding:9px;background:#e5f5ee;color:#153d34}button:disabled{opacity:.45}</style>' +
            '<div><span>点选要隐藏的广告</span><button disabled>扩大范围</button><button disabled>隐藏</button><button>取消</button></div>';
        const [expand, hide, cancel] = shadow.querySelectorAll('button');
        let selected;
        function update() {
            if (!selected) return;
            const box = selected.getBoundingClientRect();
            for (const key of ['top', 'left', 'width', 'height']) {
                highlight.style.setProperty(key, `${box[key]}px`, 'important');
            }
            highlight.style.setProperty('display', 'block', 'important');
            hide.disabled = false;
            expand.disabled = selected.parentElement === document.body;
        }
        document.body.append(highlight, panel);
        signal.addEventListener('abort', () => { highlight.remove(); panel.remove(); });
        cancel.addEventListener('click', endPicking);
        expand.addEventListener('click', () => { selected = selected.parentElement; update(); });
        hide.addEventListener('click', () => {
            const selector = selectorFor(selected);
            if (selector) window.LightlyAdSelection.postMessage(JSON.stringify({token, selector}));
            endPicking();
        });
        window.addEventListener('click', event => {
            if (event.composedPath().includes(panel) || !(event.target instanceof Element) ||
                event.target === document.body || event.target === document.documentElement) return;
            event.preventDefault();
            event.stopImmediatePropagation();
            selected = event.target.closest('a[href]') || event.target;
            update();
        }, {capture: true, signal});
        window.addEventListener('scroll', update, {passive: true, signal});
        window.addEventListener('keydown', event => { if (event.key === 'Escape') endPicking(); }, {signal});
    }

    window.__lightlyAds = {configure, preparePromotionPage, prepareSeniuPage, beginPicking, endPicking};
})();
