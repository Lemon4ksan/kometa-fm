namespace loon;

import std;
import src.core.frame;
import src.core.layout;
import src.core.paragraph;
import src.core.style;
import src.core.text;

struct Date { year: i32, month: u8, day: u8 }

struct CalendarEvent {
    date:  Date,
    style: StylePatch,
}

enum Weekday { Sunday, Monday, Tuesday, Wednesday, Thursday, Friday, Saturday }

struct Calendar {
    style:             Style   = Style { .. },
    month_style:       Style   = Style { bold: true, .. },
    weekday_style:     Style   = Style { dim: true, .. },
    surrounding_style: Style   = Style { dim: true, .. },
    first_weekday:     Weekday = Weekday.Sunday,
    month_header:      bool    = true,
    weekdays:          bool    = true,
    surrounding:       bool    = false,
}

fn days_in_month(year: i32, month: u8) -> i32 {
    if month < 1 || month > 12 { return 0; }
    if month == 2 {
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
        return if leap { 29 } else { 28 };
    }
    let months: i32[12] = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
    return months[month - 1];
}

fn detail_weekday_index(day: Weekday) -> i64 {
    match day { Sunday => 0, Monday => 1, Tuesday => 2, Wednesday => 3, Thursday => 4, Friday => 5, Saturday => 6 }
}

// Gregorian days are calculated within a 400-year cycle to handle signed years.
fn weekday(date: Date) -> Weekday, bool {
    if date.day < 1 || date.day > days_in_month(date.year, date.month) { return Weekday.Sunday, false; }
    var year = (date.year as i64) % 400;
    if date.month < 3 { year -= 1; }
    year %= 400;
    let month_starts = [0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4];
    let index = (year + year / 4 - year / 100 + year / 400 + month_starts[date.month - 1] + date.day) % 7;
    let days = [Weekday.Sunday, Weekday.Monday, Weekday.Tuesday, Weekday.Wednesday, Weekday.Thursday, Weekday.Friday, Weekday.Saturday];
    return days[index], true;
}

fn detail_neighbor_month(year: i32, month: u8, delta: i32) -> Date {
    let index = ((year as i64) * 12) + month - 1 + delta;
    let next_year = clamp(div_euclid(index, 12), -2147483648, MAX_COORDINATE) as i32;
    return Date { next_year, ((index % 12) + 1) as u8, 1 };
}

fn calendar(frame: Frame&, area: Rect, year: i32, month: u8, events: const CalendarEvent[:] = [],
            options: Calendar = Calendar { .. }) {
    fill(frame, area, options.style);
    let clip = intersect(frame.area, area);
    if clip.width == 0 || clip.height == 0 { return; }
    let count = days_in_month(year, month);
    if count == 0 { return; }
    let day_one, _ = weekday(Date { year, month, 1 });
    let first = detail_weekday_index(options.first_weekday);
    let offset = (detail_weekday_index(day_one) - first) % 7;
    let previous = detail_neighbor_month(year, month, -1);
    let next = detail_neighbor_month(year, month, 1);
    let names = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"];
    let weekdays = ["Su", "Mo", "Tu", "We", "Th", "Fr", "Sa"];
    let cell_width = min(3, max(1, area.width / 7));
    let x = (area.x as i64) + max(0, area.width - cell_width * 7) / 2;
    var row = area.y as i64;
    let bottom = detail_bottom(clip);
    if options.month_header {
        let caption = str(names[month - 1], " ", year);
        let left = area.x + detail_aligned(Align.Center, area.width, text_width(caption));
        if row >= clip.y && row < bottom && left <= MAX_COORDINATE { text(frame, area, left as i32, row as i32, caption, options.month_style); }
        row += 1;
    }
    if options.weekdays {
        if row >= clip.y && row < bottom {
            for i in 7 {
                let col = x + i * cell_width;
                if col <= MAX_COORDINATE {
                    let cell = intersect(area, Rect { col as i32, row as i32, cell_width, 1 });
                    text(frame, cell, cell.x, cell.y, weekdays[(first + i) % 7], options.weekday_style);
                }
            }
        }
        row += 1;
    }
    let weeks = (offset + count + 6) / 7;
    for week in weeks {
        let y = row + week;
        if y >= bottom { break; }
        if y < clip.y { continue; }
        for i in 7 {
            let day = week * 7 + i - offset + 1;
            let current = day >= 1 && day <= count;
            if !current && !options.surrounding { continue; }
            let col = x + i * cell_width;
            if col > MAX_COORDINATE { break; }
            var date = Date { year, month, 1 };
            if day < 1 { date = Date { previous.year, previous.month, (days_in_month(previous.year, previous.month) + day) as u8 }; }
            else if day > count { date = Date { next.year, next.month, (day - count) as u8 }; }
            else { date.day = day as u8; }
            var style = if current { options.style } else { options.surrounding_style };
            for event in events { if event.date == date { style = patch_style(style, event.style); } }
            let value = str(date.day);
            let cell = intersect(area, Rect { col as i32, y as i32, cell_width, 1 });
            let aligned = min(MAX_COORDINATE, col + max(0, min(2, cell_width) - value.len)) as i32;
            text(frame, cell, aligned, cell.y, value, style);
        }
    }
}
