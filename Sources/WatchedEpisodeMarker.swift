import Foundation

/// 在网站自己的选集网格上标出「上次看到哪一集」。
///
/// 站点 DOM 千差万别，这里只做保守匹配：
/// 1. 从播放历史里挑出标题能对上当前页面正文的那一部（取最长匹配，避免短标题误命中）；
/// 2. 在该页里找文本等于这一集名字、或等于「第 N 集」的可点元素；
/// 3. 给命中元素描边并挂一行「上次看到 MM:SS」。
/// 匹配不到就不动 DOM，宁可没有标记也不乱标。
enum WatchedEpisodeMarker {
    private struct StoredEntry: Decodable {
        struct Playback: Decodable {
            let videoTitle: String
            let episodeName: String
        }
        let playback: Playback
        let position: Double
    }

    private struct Mark: Encodable {
        let title: String
        let episode: String
        let seconds: Int
    }

    /// 直接读历史存储，避免依赖 MainActor 上的单例（这里会被 WebView 配置线程调用）。
    private static func payloadJSON() -> String {
        guard let data = UserDefaults.standard.data(forKey: "tvboxPlaybackHistory"),
              let entries = try? JSONDecoder().decode([StoredEntry].self, from: data) else {
            return "[]"
        }
        let marks = entries.prefix(50).map { entry in
            Mark(
                title: entry.playback.videoTitle,
                episode: entry.playback.episodeName,
                seconds: max(0, Int(entry.position.rounded()))
            )
        }
        guard let encoded = try? JSONEncoder().encode(Array(marks)),
              let text = String(data: encoded, encoding: .utf8) else { return "[]" }
        return text
    }

    static func script() -> String {
        let json = payloadJSON()
        return #"""
        (function(){
          var marks = \#(json);
          if (!marks || !marks.length) return;
          function norm(s){
            return (s || '')
              .replace(/\s+/g, '')
              .replace(/[《》「」『』【】\[\]（）()<>“”"'’‘·．,，.。:：;；!！?？—－\-_|/\\]/g, '')
              .replace(/第0*(\d+)/g, '第$1');
          }
          function clock(sec){
            var m = Math.floor(sec / 60), s = sec % 60;
            if (m <= 0) return s + '秒';
            return m + '分' + (s < 10 ? '0' + s : s) + '秒';
          }
          function pageText(){
            var body = (document.body && document.body.innerText) || '';
            return norm((document.title || '') + ' ' + body.slice(0, 8000));
          }
          function pickMark(){
            var text = pageText(), best = null, bestLength = 0;
            marks.forEach(function(mark){
              var title = norm(mark.title);
              if (!title || text.indexOf(title) < 0) return;
              if (title.length > bestLength) { best = mark; bestLength = title.length; }
            });
            return best;
          }
          function clearMarks(){
            var old = document.querySelectorAll('[data-hls-watched]');
            Array.prototype.forEach.call(old, function(el){
              el.removeAttribute('data-hls-watched');
              el.style.outline = '';
              el.style.outlineOffset = '';
              el.style.background = '';
              var badge = el.querySelector('[data-hls-watched-badge]');
              if (badge) badge.remove();
            });
          }
          function apply(){
            var mark = pickMark();
            if (!mark) {
              // 页面标题和入库标题对不上时（站点改名、线路名不同），退一步：
              // 只有页面上确实像一张选集网格（≥2 个「第 N 集」）才敢用最近播放的那条。
              var episodeLabels = 0;
              Array.prototype.forEach.call(document.querySelectorAll('a,button,span,div,li'), function(el){
                if (episodeLabels >= 2) return;
                if (el.children && el.children.length > 1) return;
                if (/^第\d+集$/.test(norm(el.textContent))) episodeLabels += 1;
              });
              if (episodeLabels < 2) return false;
              mark = marks[0];
            }
            var target = norm(mark.episode);
            if (!target) return false;
            var numberMatch = target.match(/第(\d+)/);
            var targetNumber = numberMatch ? numberMatch[1] : null;
            var candidates = document.querySelectorAll('a,button,[role="button"],[onclick],li,span,div');
            var hit = 0;
            Array.prototype.forEach.call(candidates, function(el){
              if (el.children && el.children.length > 2) return;
              if (el.getAttribute('data-hls-watched')) return;
              var text = norm(el.textContent);
              if (!text || text.length > 16) return;
              var matched = text === target;
              if (!matched && targetNumber) {
                var episodeMatch = text.match(/^第(\d+)集?$/);
                matched = !!episodeMatch && episodeMatch[1] === targetNumber;
                // 有的站点格子上只写编号（01 / 1）。
                if (!matched && /^\d+$/.test(text)) {
                  matched = String(parseInt(text, 10)) === String(parseInt(targetNumber, 10));
                }
              }
              if (!matched) return;
              hit += 1;
              el.setAttribute('data-hls-watched', '1');
              el.style.outline = '2px solid rgba(52,211,153,0.9)';
              el.style.outlineOffset = '2px';
              el.style.borderRadius = '8px';
              el.style.background = 'rgba(52,211,153,0.16)';
              if (!el.querySelector('[data-hls-watched-badge]')) {
                var badge = document.createElement('div');
                badge.setAttribute('data-hls-watched-badge', '1');
                badge.textContent = '上次看到' + (mark.seconds > 5 ? ' ' + clock(mark.seconds) : '');
                badge.style.cssText = 'margin-top:4px;font-size:10px;line-height:1.2;font-weight:600;color:#34d399;text-align:center;';
                el.appendChild(badge);
              }
            });
            return hit > 0;
          }
          clearMarks();
          var tries = 0;
          var timer = setInterval(function(){
            tries += 1;
            if (apply() || tries >= 20) clearInterval(timer);
          }, 700);
          apply();
        })();
        """#
    }
}
