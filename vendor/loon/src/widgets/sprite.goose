namespace loon;

import src.core.frame;
import src.core.layout;
import src.core.style;

// Draw arbitrary monospaced art. Each line is clipped as a separate line of text.
fn sprite(frame: Frame&, area: Rect, art: const u8[:], style: Style = Style { .. }) {
    var at = 0;
    var y = area.y as i64;
    let clip = intersect(frame.area, area);
    while at < art.len && y < detail_bottom(clip) {
        var end = at;
        while end < art.len && art[end] != '\n' { end += 1; }
        if y >= clip.y { text(frame, clip, area.x, y as i32, art[at..end], style); }
        if end == art.len { break; }
        at = end + 1;
        y += 1;
    }
}

fn loon_logo(frame: Frame&, area: Rect, style: Style = Style { bold: true, .. }) {
    sprite(frame, area, "╻  ┏━┓┏━┓┏┓╻\n┃  ┃ ┃┃ ┃┃┗┫\n┗━╸┗━┛┗━┛╹ ╹", style);
}

fn loon_mascot(frame: Frame&, area: Rect, style: Style = Style { .. }) {
    sprite(frame, area, "      ◉══╸\n   ╭──╯\n╭──╯ ░░╮\n╰━━━━━━╯", style);
}
