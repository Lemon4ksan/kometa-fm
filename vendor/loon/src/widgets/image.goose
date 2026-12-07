namespace loon;

import std;
import src.core.layout;
import .surface;

const MAX_IMAGE_DIMENSION = 4096;
const IMAGE_CLEAR: u8 = 255;

// A small palette-indexed bitmap. Index 255 is transparent.
root struct Image {
    width:   i32        = 0,
    height:  i32        = 0,
    indices: u8[>..]    = [],
    palette: Pixel[>..] = [],
}

// Build an image from rows of text separated by newlines. Each character in `keys` names the palette
// entry at the same position; `.` is always transparent. A leading and trailing newline are ignored so
// the art can start on its own line. Rows must have equal length and use only known characters. A
// rejected image leaves `image` unchanged.
fn image_parse(image: Image&, art: const u8[:], keys: const u8[:], palette: const Pixel[:]) -> bool {
    if keys.len != palette.len || palette.len > 254 { return false; }
    for i in keys.len {
        if keys[i] == '.' || keys[i] == '\n' { return false; }
        for j in i { if keys[j] == keys[i] { return false; } }
    }
    var text = art;
    if text.len > 0 && text[0] == '\n' { text = text[1..]; }
    if text.len > 0 && text[text.len - 1] == '\n' { text = text[..text.len - 1]; }
    if text.len == 0 { return false; }
    var next = Image { .. };
    var at = 0;
    while at <= text.len {
        var end = at;
        while end < text.len && text[end] != '\n' { end += 1; }
        let row = text[at..end];
        if row.len == 0 || row.len > MAX_IMAGE_DIMENSION || next.height >= MAX_IMAGE_DIMENSION { return false; }
        if next.height == 0 { next.width = row.len as i32; }
        else if row.len != next.width { return false; }
        for byte in row {
            var index = IMAGE_CLEAR;
            if byte != '.' {
                var found = false;
                for k in keys.len { if keys[k] == byte { index = k as u8; found = true; } }
                if !found { return false; }
            }
            next.indices.push(index);
        }
        next.height += 1;
        at = end + 1;
    }
    next.palette.append(palette);
    image.width = next.width;
    image.height = next.height;
    image.indices.clear();
    image.indices.append(next.indices);
    image.palette.clear();
    image.palette.append(next.palette);
    return true;
}

fn image_pixel(image: const Image&, x: i32, y: i32) -> Pixel {
    if x < 0 || y < 0 || x >= image.width || y >= image.height { return Pixel { .. }; }
    let index = image.indices[(y as i64) * image.width + x];
    return if index == IMAGE_CLEAR { Pixel { .. } } else { image.palette[index] };
}

// Draw an image with its top-left corner at (x, y), optionally mirrored. Clipped to the surface,
// transparent pixels are skipped and translucent palette colors blend.
fn draw_image(surface: Surface&, image: const Image&, x: i32, y: i32, flip_x: bool = false, flip_y: bool = false) {
    let clip = intersect(Rect { 0, 0, surface.width, surface.height },
                         Rect { x, y, image.width, image.height });
    for row in clip.height {
        let dy = clip.y + row;
        let sy = (dy as i64) - y;
        let source_y = if flip_y { image.height - 1 - sy } else { sy };
        for col in clip.width {
            let dx = clip.x + col;
            let sx = (dx as i64) - x;
            let source_x = if flip_x { image.width - 1 - sx } else { sx };
            let index = image.indices[source_y * image.width + source_x];
            if index != IMAGE_CLEAR { surface_draw(surface, dx, dy, image.palette[index]); }
        }
    }
}
