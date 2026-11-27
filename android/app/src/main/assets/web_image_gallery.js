(function (token, preserveSiteViewer) {
    if (window.__lightlyImageGallery) return;

    const contentRoot = 'article, main, [role="main"], .article-content, .tupian-detail-content';
    const decorative = 'header, nav, footer, aside, [role="navigation"], [hidden], ' +
        '[aria-hidden="true"], img[class*="avatar"], img[class*="logo"], img[class*="icon"]';
    const interactive = 'a[href], button, [role="link"], [role="button"], label, ' +
        '[onclick], [contenteditable="true"], [data-lightbox], [data-gallery], ' +
        '[role="dialog"], [aria-modal="true"], [class*="swiper"], ' +
        '[class*="carousel"], [class*="image-viewer"]';

    const localIds = new WeakMap();
    const localImages = new Map();
    let nextLocalId = 0;
    let touchedImage = null;

    function inlineImage(image) {
        const source = image.currentSrc || image.getAttribute('src') || '';
        const header = /^data:image\/[a-z0-9.+-]+;base64,/i.exec(source);
        return header && image.complete && image.naturalWidth > 0 &&
            source.length - header[0].length <= 32 * 1024 * 1024
            ? source.slice(header[0].length) : null;
    }

    function imageSource(image) {
        if (inlineImage(image)) {
            if (!localIds.has(image)) localIds.set(image, 'lightly-page-image:' + ++nextLocalId);
            return localIds.get(image);
        }
        const lazy = image.getAttribute('data-src') || image.getAttribute('data-original') ||
            image.getAttribute('data-lazy-src');
        const primary = image.currentSrc || image.getAttribute('src');
        if (image.hasAttribute('data-pic-base64') && primary &&
            primary.indexOf('/default/loading/') !== -1) return null;
        const sources = image.naturalWidth <= 32 ? [lazy, primary] : [primary, lazy];
        for (const source of sources) {
            if (!source) continue;
            try {
                const url = new URL(source, document.baseURI);
                if ((url.protocol === 'https:' || url.protocol === 'http:') &&
                    !url.username && !url.password) return url.href;
            } catch (_) {}
        }
        return null;
    }

    function isContentImage(image) {
        if (image.closest(decorative)) return false;
        const bounds = image.getBoundingClientRect();
        if (bounds.width >= 96 && bounds.height >= 72) return true;
        if (bounds.width === 0 || image.complete) return false;
        const lazy = image.loading === 'lazy' || image.hasAttribute('data-src') ||
            image.hasAttribute('data-original') || image.hasAttribute('data-lazy-src');
        return lazy && bounds.width >= 96;
    }

    function collect(selectedSource) {
        const images = Array.from(document.images);
        const selected = images.find(image => imageSource(image) === selectedSource);
        localImages.clear();
        if (!selected || selected.closest(decorative)) {
            const contents = selected && inlineImage(selected);
            if (contents) localImages.set(selectedSource, contents);
            return [selectedSource];
        }
        const root = selected.closest(contentRoot) || document.body;
        const ordered = new Map();
        for (const image of root.querySelectorAll('img')) {
            if (image !== selected && !isContentImage(image)) continue;
            const source = imageSource(image);
            if (source && !ordered.has(source)) ordered.set(source, image);
        }
        const gallery = Array.from(ordered.keys());
        const index = gallery.indexOf(selectedSource);
        if (index < 0) return [selectedSource];
        const start = Math.max(0, Math.min(index - 96, gallery.length - 192));
        const result = gallery.slice(start, start + 192);
        for (const source of result) {
            const contents = inlineImage(ordered.get(source));
            if (contents) localImages.set(source, contents);
        }
        return result;
    }

    window.__lightlyImageGallery = {
        collect,
        touchedSource() {
            if (!touchedImage || !inlineImage(touchedImage)) return null;
            const source = imageSource(touchedImage);
            localImages.set(source, inlineImage(touchedImage));
            return source;
        },
        read(source, offset, length) {
            const image = localImages.get(source);
            if (image === undefined) return null;
            return offset === -1 ? image.length : image.slice(offset, offset + length);
        }
    };
    document.addEventListener('touchstart', event => {
        touchedImage = event.isTrusted && event.target instanceof HTMLImageElement
            ? event.target : null;
    }, {capture: true, passive: true});
    if (preserveSiteViewer) return;
    window.addEventListener('click', event => {
        if (!event.isTrusted || event.defaultPrevented || event.button !== 0 ||
            event.ctrlKey || event.metaKey || event.shiftKey ||
            !(event.target instanceof HTMLImageElement)) return;
        const image = event.target;
        if (image.closest(interactive) || !isContentImage(image)) return;
        const source = imageSource(image);
        if (source) {
            location.href = 'lightly-image-viewer://open/' + token + '?src=' +
                encodeURIComponent(source);
        }
    });
})
