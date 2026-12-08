(() => {
    if (!/^https?:$/.test(location.protocol) || window.__lightlyVideoOverlay) return;
    const messageKey = '__lightlyMediaFrame';
    const playback = new WeakMap();
    const protectedSources = new WeakMap();
    const playlists = new WeakMap();
    const frames = new WeakMap();
    const videoSamples = new WeakMap();
    let nextRequest = 0;
    let lastVideo = null;
    let lastFrame = null;
    let lastSource = '';
    let lastWork = '';

    function observe(doc) {
        if (playlists.has(doc)) return;
        const recent = new Map();
        const remember = entries => {
            for (const entry of entries) {
                if (!['fetch', 'xmlhttprequest', 'video'].includes(entry.initiatorType) ||
                    !/^https?:\/\/[^?#]+\.(?:m3u8|mpd)(?:[?#]|$)/i.test(entry.name)) continue;
                recent.delete(entry.name);
                recent.set(entry.name, entry.startTime);
                if (recent.size > 12) recent.delete(recent.keys().next().value);
            }
        };
        const view = doc.defaultView;
        playlists.set(doc, {recent, remember});
        remember(view.performance.getEntriesByType('resource'));
        if (view.PerformanceObserver?.supportedEntryTypes.includes('resource')) {
            const observer = new view.PerformanceObserver(list => remember(list.getEntries()));
            observer.observe({type: 'resource', buffered: true});
        }
        doc.addEventListener('playing', event => {
            const video = event.target;
            if (video.localName === 'video' && playback.get(video)?.source !== video.currentSrc) {
                playback.set(video, {source: video.currentSrc});
            }
        }, true);
        doc.addEventListener('encrypted', event => {
            const video = event.target;
            if (video.localName === 'video' || video.localName === 'bwp-video') {
                protectedSources.set(video, video.currentSrc);
            }
        }, true);
    }

    function mediaUrl(video, doc, onlyVideo) {
        const source = video.currentSrc;
        if (!source) return null;
        if (/^https?:\/\//i.test(source)) return source;
        if (!onlyVideo || !source.startsWith('blob:')) return null;
        // An HLS player can fetch both a master playlist and one or more variants.
        // Prefer the latest playlist in this frame for a single active video.
        const {recent, remember} = playlists.get(doc);
        if (!recent.size) remember(doc.defaultView.performance.getEntriesByType('resource'));
        return Array.from(recent.keys()).pop() ?? null;
    }

    function douyinWorkId(url) {
        const direct = /^\/video\/(\d{8,30})\/?$/.exec(url.pathname);
        if (direct) return direct[1];
        const ids = url.searchParams.getAll('modal_id');
        return /^\/jingxuan\/?$/.test(url.pathname) && ids.length === 1 &&
            /^\d{8,30}$/.test(ids[0]) ? ids[0] : null;
    }

    function douyinCardWorkId(video, doc) {
        let playerFiber;
        const cards = [];
        for (let element = video; element && element !== doc.body; element = element.parentElement) {
            if (element !== video && element.querySelectorAll('video').length !== 1) break;
            for (const name of ['data-aweme-id', 'data-video-id', 'data-item-id']) {
                const id = element.getAttribute(name);
                if (id && /^\d{8,30}$/.test(id)) return id;
            }
            const key = Object.getOwnPropertyNames(element).find(name => name.startsWith('__reactFiber$'));
            if (!playerFiber && key) playerFiber = element[key];
            if (element !== video) cards.push(element);
        }
        // Some recommendation cards provide the work only via player props.
        for (let fiber = playerFiber, depth = 0; fiber && depth < 24; fiber = fiber.return, ++depth) {
            const node = fiber.stateNode;
            if (node instanceof doc.defaultView.Element && node.querySelectorAll('video').length > 1) break;
            const ids = new Set();
            const collect = (work, remaining) => {
                if (!work || typeof work !== 'object' || Array.isArray(work)) return;
                const id = work.aweme_id ?? work.awemeId ?? (work.video && (work.desc || work.author) ? work.id : null);
                if (typeof id === 'string' && /^\d{8,30}$/.test(id)) ids.add(id);
                if (!remaining) return;
                for (const key of ['aweme', 'awemeInfo', 'awemeDetail', 'awemeData',
                    'item', 'itemInfo', 'itemData', 'videoInfo', 'data']) collect(work[key], remaining - 1);
            };
            collect(fiber.memoizedProps, 3);
            if (ids.size === 1) return ids.values().next().value;
            if (ids.size > 1) break;
        }
        for (const card of cards) {
            const ids = new Set();
            for (const link of card.querySelectorAll('a[href]')) {
                try {
                    const url = new URL(link.href);
                    if (url.origin !== doc.location.origin) continue;
                    const id = douyinWorkId(url);
                    if (id) ids.add(id);
                } catch (_) {}
            }
            if (ids.size) return ids.size === 1 ? ids.values().next().value : null;
        }
        return null;
    }

    function bilibiliWork(doc) {
        const location = doc.location;
        if (location.protocol !== 'https:' || location.port) return null;
        return ['www.bilibili.com', 'm.bilibili.com', 'bilibili.com'].includes(location.hostname) &&
            /^\/video\/(?:BV[A-Za-z0-9]{10}|av\d+)\/?$/.test(location.pathname) ? location.href : null;
    }

    function douyinWork(video, doc) {
        const location = doc.location;
        if (location.protocol !== 'https:' || location.port) return null;
        if (location.hostname !== 'www.douyin.com' || /^\/live(?:\/|$)/.test(location.pathname)) return null;
        const id = douyinWorkId(new URL(location.href)) ?? douyinCardWorkId(video, doc);
        return id ? `https://www.douyin.com/video/${id}` : null;
    }

    function intersect(a, b) {
        return {left: Math.max(a.left, b.left), top: Math.max(a.top, b.top),
            right: Math.min(a.right, b.right), bottom: Math.min(a.bottom, b.bottom)};
    }

    function videoMetrics(video) {
        const view = video.ownerDocument.defaultView;
        const style = view.getComputedStyle(video);
        const width = video.videoWidth;
        const height = video.videoHeight;
        const boxWidth = video.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight);
        const boxHeight = video.clientHeight - parseFloat(style.paddingTop) - parseFloat(style.paddingBottom);
        let outputWidth = boxWidth;
        let outputHeight = boxHeight;
        if (width > 0 && height > 0 && style.objectFit !== 'fill') {
            const fit = Math.min(boxWidth / width, boxHeight / height);
            const scale = style.objectFit === 'contain' ? fit :
                style.objectFit === 'scale-down' ? Math.min(1, fit) : 1;
            if (style.objectFit !== 'cover') {
                outputWidth = Math.min(boxWidth, width * scale);
                outputHeight = Math.min(boxHeight, height * scale);
            }
        }
        const metrics = {width, height, outputWidth, outputHeight};
        const quality = video.getVideoPlaybackQuality?.();
        const point = {
            source: video.currentSrc, width, height, rate: video.playbackRate,
            time: performance.now() / 1000, position: video.currentTime,
            total: quality?.totalVideoFrames, dropped: quality?.droppedVideoFrames,
            bytes: video.webkitVideoDecodedByteCount,
            playing: !video.paused && !video.ended && !video.seeking && video.readyState >= 2,
        };
        const previous = videoSamples.get(video);
        const sameStream = previous && previous.source === point.source &&
            previous.width === width && previous.height === height;
        const elapsed = point.time - previous?.time;
        const advanced = point.position - previous?.position;
        if (!sameStream || !point.playing || !previous.playing || point.rate !== previous.rate ||
            elapsed > 3.5 || advanced < 0 || Math.abs(advanced - elapsed * point.rate) > 0.35) {
            if (sameStream && !video.seeking && !point.playing &&
                advanced >= 0 && advanced <= elapsed * previous.rate + 0.35) {
                point.fps = previous.fps;
                point.bitrate = previous.bitrate;
            }
            videoSamples.set(video, point);
        } else if (elapsed >= 1.2 && advanced >= 0.3) {
            const frames = point.total - previous.total;
            const presented = frames - (point.dropped - previous.dropped);
            const bytes = point.bytes - previous.bytes;
            point.fps = frames > 0 ? frames / advanced : undefined;
            point.outputFps = presented > 0 && presented <= frames ? presented / elapsed : undefined;
            point.bitrate = bytes > 0 ? bytes * 8 / advanced : bytes === 0 ? previous.bitrate : undefined;
            point.sampled = true;
            videoSamples.set(video, point);
        }
        const {fps, outputFps, bitrate, sampled} = videoSamples.get(video);
        const canSample = Number.isFinite(point.total) || point.bytes > 0;
        return {...metrics, fps, outputFps, bitrate, sampling: point.playing && canSample && !sampled};
    }

    function scan(maxDepth = 3, includeMetrics = false) {
        const viewport = window.visualViewport;
        const left = viewport?.offsetLeft ?? 0;
        const top = viewport?.offsetTop ?? 0;
        const width = viewport?.width ?? window.innerWidth;
        const height = viewport?.height ?? window.innerHeight;
        if (width < 1 || height < 1) return null;
        let best = null;
        let score = 0;
        function consider(video, frame, source, rect, playing) {
            const visibleWidth = rect.right - rect.left;
            const visibleHeight = rect.bottom - rect.top;
            if (visibleWidth < 120 || visibleHeight < 100) return;
            const rank = (playing ? 3 : 1) * visibleWidth * visibleHeight;
            if (rank <= score) return;
            score = rank;
            best = {video, frame, ...source, playing, left: (rect.left - left) / width,
                top: (rect.top - top) / height, right: (rect.right - left) / width,
                bottom: (rect.bottom - top) / height};
        }
        function visit(doc, x, y, clip, depth) {
            observe(doc);
            const fullscreen = doc.fullscreenElement ?? doc.webkitFullscreenElement;
            const inFullscreen = element => !fullscreen || fullscreen.contains(element);
            const place = rect => ({left: x + rect.left, top: y + rect.top,
                right: x + rect.right, bottom: y + rect.bottom});
            const workPage = bilibiliWork(doc);
            const bilibiliPlayer = '#bilibili-player, .bpx-player-container';
            const videos = doc.querySelectorAll(workPage
                ? 'video, #bilibili-player bwp-video, .bpx-player-container bwp-video'
                : 'video');
            for (const video of videos) {
                if (!inFullscreen(video) || video.mediaKeys || video.srcObject ||
                    (protectedSources.has(video) && protectedSources.get(video) === video.currentSrc)) continue;
                const playable = video.readyState >= 1 && video.videoWidth > 0 &&
                    (!video.paused || video.currentTime > 0 || playback.get(video)?.source === video.currentSrc);
                if (!playable && !(workPage && video.closest(bilibiliPlayer))) continue;
                const rect = intersect(place(video.getBoundingClientRect()), clip);
                if (doc.defaultView.getComputedStyle(video).visibility !== 'visible') continue;
                const url = playable ? mediaUrl(video, doc, videos.length === 1) : null;
                const work = workPage ?? douyinWork(video, doc);
                if ((!url && !work) || url?.length > 8192) continue;
                const position = Number.isFinite(video.currentTime) ? video.currentTime : 0;
                consider(video, null, {url, work, page: doc.location.href, position}, rect, video.paused === false);
            }
            if (depth >= maxDepth) return;
            for (const frame of doc.querySelectorAll('iframe')) {
                const child = frame.contentWindow;
                if (!child || !inFullscreen(frame) || doc.defaultView.getComputedStyle(frame).visibility !== 'visible') continue;
                const rect = place(frame.getBoundingClientRect());
                const visible = intersect(rect, clip);
                if (visible.right - visible.left < 120 || visible.bottom - visible.top < 100) continue;
                const inner = frame.contentDocument;
                if (doc !== document) {
                    if (inner?.defaultView) visit(inner, rect.left + frame.clientLeft, rect.top + frame.clientTop, visible, depth + 1);
                    continue;
                }
                const now = performance.now();
                let state = frames.get(child);
                if (!state || state.element !== frame || state.src !== frame.src) {
                    state = {element: frame, src: frame.src};
                    frames.set(child, state);
                }
                const report = state.report;
                if (report && now - state.received < 2400) {
                    const innerLeft = rect.left + frame.clientLeft;
                    const innerTop = rect.top + frame.clientTop;
                    const mediaRect = intersect({left: innerLeft + report.left * frame.clientWidth,
                        top: innerTop + report.top * frame.clientHeight,
                        right: innerLeft + report.right * frame.clientWidth,
                        bottom: innerTop + report.bottom * frame.clientHeight}, visible);
                    consider(null, child, {url: report.url, work: report.work, page: report.page,
                        position: report.position, metrics: report.metrics}, mediaRect, report.playing);
                } else if (inner?.defaultView) {
                    visit(inner, rect.left + frame.clientLeft, rect.top + frame.clientTop, visible, depth + 1);
                }
                state.request = ++nextRequest;
                child.postMessage({[messageKey]: 'scan', request: state.request, depth: maxDepth - depth - 1,
                    includeMetrics}, '*');
            }
        }
        visit(document, 0, 0, {left, top, right: left + width, bottom: top + height}, 0);
        lastVideo = best?.video ?? null;
        lastFrame = best?.frame ?? null;
        lastSource = best?.url ?? '';
        lastWork = best?.work ?? '';
        if (!best) return null;
        const {video, frame, ...result} = best;
        result.metrics = includeMetrics ? (video ? videoMetrics(video) : result.metrics) : undefined;
        return result;
    }

    function pause(source) {
        if (!source || (lastSource !== source && lastWork !== source)) return;
        if (lastVideo?.isConnected) lastVideo.pause?.();
        const state = lastFrame && frames.get(lastFrame);
        if (state?.origin) lastFrame.postMessage({[messageKey]: 'pause', source}, state.origin);
    }

    function fullscreenVideo(doc, requireFullscreen = false) {
        const root = doc.fullscreenElement ?? doc.webkitFullscreenElement;
        if (!root && requireFullscreen) return null;
        const isVideo = element => (element.localName === 'video' || element.localName === 'bwp-video') &&
            element.readyState >= 1 && Number.isFinite(element.currentTime);
        if (root?.localName === 'iframe') {
            const child = root.contentDocument;
            return child ? fullscreenVideo(child) : null;
        }
        if (root && isVideo(root)) return root;
        let best = null;
        let rank = 0;
        for (const video of (root ?? doc).querySelectorAll('video, bwp-video')) {
            if (!isVideo(video)) continue;
            const rect = video.getBoundingClientRect();
            const area = rect.width * rect.height * (video.paused ? 1 : 3);
            if (area > rank && doc.defaultView.getComputedStyle(video).visibility === 'visible') {
                best = video;
                rank = area;
            }
        }
        if (!best && !root && lastVideo?.isConnected && isVideo(lastVideo)) return lastVideo;
        return best;
    }

    let temporaryPlayback = null;
    let fastSeekTimer = null;

    function stopFastSeek(state) {
        if (!state.fastSeek) return;
        window.clearInterval(fastSeekTimer);
        fastSeekTimer = null;
        if (state.video.muted) state.video.muted = state.fastSeek.wasMuted;
        state.fastSeek = null;
    }

    function restorePlaybackRate() {
        if (!temporaryPlayback) return;
        const state = temporaryPlayback;
        temporaryPlayback = null;
        stopFastSeek(state);
        const {video, originalRate, rate} = state;
        if (video.playbackRate === rate) {
            try { video.playbackRate = originalRate; } catch (_) {}
        }
    }

    function fastSeekPosition(state, now) {
        const {from, started, rate} = state.fastSeek;
        return Math.min(state.video.duration, from + (now - started) * rate / 1000);
    }

    function fastSeekTick() {
        const state = temporaryPlayback;
        if (!state?.fastSeek) return;
        const {video} = state;
        if (video.paused || video.ended || !Number.isFinite(video.duration)) {
            restorePlaybackRate();
        } else if (!video.seeking) {
            const target = fastSeekPosition(state, performance.now());
            seekVideo(video, target, true);
            if (target === video.duration) {
                window.clearInterval(fastSeekTimer);
                fastSeekTimer = null;
            }
        }
    }

    function changeTemporaryRate(video, rate) {
        const state = temporaryPlayback ?? {
            video, originalRate: video.playbackRate, rate: video.playbackRate,
            rejectedRate: Infinity, fastSeek: null,
        };
        if (rate < state.rejectedRate) {
            try {
                video.playbackRate = rate;
                state.rate = video.playbackRate;
                if (state.rate === rate) {
                    stopFastSeek(state);
                    temporaryPlayback = state;
                    return;
                }
            } catch (_) {}
            state.rejectedRate = rate;
        }
        if (rate <= state.originalRate || !Number.isFinite(video.duration) || video.duration <= 0) return;
        const now = performance.now();
        const before = state.fastSeek;
        state.fastSeek = {
            from: before ? fastSeekPosition(state, now) : video.currentTime,
            started: now,
            rate,
            wasMuted: before?.wasMuted ?? video.muted,
        };
        if (!before) video.muted = true;
        temporaryPlayback = state;
        if (fastSeekTimer === null) fastSeekTimer = window.setInterval(fastSeekTick, 250);
    }

    function fullscreenGesture(command) {
        if (typeof command !== 'string') return;
        if (command === 'restore') {
            restorePlaybackRate();
            return;
        }
        if (command.startsWith('rate:')) {
            const rate = Number(command.slice(5));
            if (!Number.isFinite(rate) || rate < 0.5 || !Number.isInteger(rate * 2)) return;
            const video = temporaryPlayback?.video ?? fullscreenVideo(document);
            if (!video || video.paused || video.ended || !Number.isFinite(video.playbackRate)) return;
            changeTemporaryRate(video, rate);
            return;
        }
        if (!/^-?\d{1,5}$/.test(command)) return;
        const video = fullscreenVideo(document);
        if (!video) return;
        const offset = Number(command);
        if (offset === 0 || Math.abs(offset) > 30000) return;
        seekVideo(video, video.currentTime + offset / 1000);
    }

    function seekVideo(video, target, forwardOnly = false) {
        const ranges = video.seekable;
        let closest = null;
        for (let i = 0; i < (ranges?.length ?? 0); ++i) {
            const candidate = Math.min(ranges.end(i), Math.max(ranges.start(i), target));
            if (closest === null || Math.abs(candidate - target) < Math.abs(closest - target)) closest = candidate;
        }
        if (closest === null && Number.isFinite(video.duration) && video.duration > 0) {
            closest = Math.min(video.duration, Math.max(0, target));
        }
        if (closest !== null && (!forwardOnly || closest > video.currentTime)) {
            try { video.currentTime = closest; } catch (_) {}
        }
    }

    const gestureBridge = window.LightlyVideoGesture;
    let reportedFullscreen = 'inactive';
    function reportFullscreen() {
        const video = fullscreenVideo(document, true);
        const state = !video ? 'inactive' : video.paused || video.ended ? 'paused' :
            video.seeking ? 'seeking' : 'playing';
        const report = video?.controls ? state + ':native' : state;
        if (report === reportedFullscreen) return;
        reportedFullscreen = report;
        if (!video) restorePlaybackRate();
        gestureBridge?.postMessage(report);
    }
    if (gestureBridge) gestureBridge.onmessage = event => fullscreenGesture(event.data);
    for (const event of ['fullscreenchange', 'webkitfullscreenchange', 'loadedmetadata',
        'playing', 'pause', 'ended', 'seeking', 'seeked']) {
        document.addEventListener(event, reportFullscreen, true);
    }
    document.addEventListener('visibilitychange', () => {
        if (document.hidden) restorePlaybackRate();
    });
    window.addEventListener('pagehide', restorePlaybackRate);

    window.addEventListener('message', event => {
        const message = event.data;
        if (!message || !/^https?:\/\//.test(event.origin)) return;
        const type = message[messageKey];
        if (window !== window.parent && event.source === window.parent) {
            if (type === 'scan' && Number.isInteger(message.depth) && message.depth >= 0 && message.depth < 3) {
                window.parent.postMessage({[messageKey]: 'result', request: message.request,
                    video: scan(message.depth, message.includeMetrics === true)}, event.origin);
            } else if (type === 'pause') {
                pause(message.source);
            }
            return;
        }
        if (type !== 'result') return;
        const state = frames.get(event.source);
        if (!state || state.request !== message.request || !state.element.isConnected || state.src !== state.element.src) return;
        const video = message.video;
        state.report = null;
        const isAddress = value => typeof value === 'string' && value.length <= 8192 && /^https?:\/\//i.test(value);
        if (video && isAddress(video.page) &&
            [video.left, video.top, video.right, video.bottom].every(value => Number.isFinite(value) && value >= 0 && value <= 1)) {
            try {
                const sameFrame = new URL(video.page).origin === event.origin;
                const work = sameFrame && isAddress(video.work) && new URL(video.work).origin === event.origin ? video.work : null;
                const url = isAddress(video.url) ? video.url : null;
                if (sameFrame && (url || work)) state.report = {...video, url, work};
            } catch (_) {}
        }
        state.received = performance.now();
        state.origin = event.origin;
    });

    window.__lightlyVideoOverlay = {
        scan(includeMetrics = false) {
            const result = scan(3, includeMetrics);
            if (!result) return null;
            const ratio = devicePixelRatio * (window.visualViewport?.scale ?? 1);
            const metrics = result.metrics && {...result.metrics,
                outputWidth: Math.round(result.metrics.outputWidth * ratio),
                outputHeight: Math.round(result.metrics.outputHeight * ratio)};
            return {url: result.url, work: result.work, page: result.page, position: result.position,
                x: result.right, y: result.top, metrics};
        },
        pause,
        fullscreenGesture,
    };
    observe(document);
    reportFullscreen();
})();
