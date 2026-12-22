import cairocffi as cairo, math, sys

S = 1024
def squircle(ctx, x, y, w, h, r):
    # zaoblený čtverec ve stylu macOS (superelipsa aproximovaná křivkami)
    k = 0.62
    ctx.new_path()
    ctx.move_to(x + r, y)
    ctx.line_to(x + w - r, y)
    ctx.curve_to(x + w - r*(1-k), y, x + w, y + r*(1-k), x + w, y + r)
    ctx.line_to(x + w, y + h - r)
    ctx.curve_to(x + w, y + h - r*(1-k), x + w - r*(1-k), y + h, x + w - r, y + h)
    ctx.line_to(x + r, y + h)
    ctx.curve_to(x + r*(1-k), y + h, x, y + h - r*(1-k), x, y + h - r)
    ctx.line_to(x, y + r)
    ctx.curve_to(x, y + r*(1-k), x + r*(1-k), y, x + r, y)
    ctx.close_path()

def rrect(ctx, x, y, w, h, r):
    ctx.new_path()
    ctx.arc(x+w-r, y+r, r, -math.pi/2, 0)
    ctx.arc(x+w-r, y+h-r, r, 0, math.pi/2)
    ctx.arc(x+r, y+h-r, r, math.pi/2, math.pi)
    ctx.arc(x+r, y+r, r, math.pi, 3*math.pi/2)
    ctx.close_path()

def hexc(h, a=1.0):
    h = h.lstrip('#'); return (int(h[0:2],16)/255, int(h[2:4],16)/255, int(h[4:6],16)/255, a)

def shadow(ctx, draw_path, blur=24, dy=14, alpha=0.28):
    # měkký stín vrstvením
    for i in range(blur, 0, -3):
        ctx.save()
        ctx.translate(0, dy)
        draw_path(i)
        ctx.set_source_rgba(0, 0, 0, alpha / (blur/3) )
        ctx.fill()
        ctx.restore()

def photo(ctx, cx, cy, w, h, angle, scene, sun_x=0.72, dim=1.0):
    ctx.save()
    ctx.translate(cx, cy); ctx.rotate(math.radians(angle))
    fr = 34
    # stín karty
    for i in range(10):
        g = 2 + i*3
        rrect(ctx, -w/2 - g/2, -h/2 - g/2 + 18, w + g, h + g, 26 + g/2)
        ctx.set_source_rgba(0, 0, 0, 0.035)
        ctx.fill()
    # rámeček
    rrect(ctx, -w/2, -h/2, w, h, 26)
    ctx.set_source_rgba(*hexc('#FFFFFF'))
    ctx.fill()
    # obraz
    ix, iy, iw, ih = -w/2 + fr, -h/2 + fr, w - 2*fr, h - 2*fr
    ctx.save()
    rrect(ctx, ix, iy, iw, ih, 12); ctx.clip()
    sky = cairo.LinearGradient(0, iy, 0, iy+ih)
    for off, col in scene['sky']: sky.add_color_stop_rgba(off, *hexc(col))
    ctx.rectangle(ix, iy, iw, ih); ctx.set_source(sky); ctx.paint()
    # slunce
    ctx.new_path()
    ctx.arc(ix + iw*sun_x, iy + ih*0.3, iw*0.1, 0, 2*math.pi)
    ctx.set_source_rgba(*hexc(scene['sun'])); ctx.fill()
    # hory vzadu
    ctx.new_path()
    ctx.move_to(ix - 10, iy + ih)
    ctx.line_to(ix + iw*0.05, iy + ih*0.62)
    ctx.line_to(ix + iw*0.36, iy + ih*0.38)
    ctx.line_to(ix + iw*0.62, iy + ih*0.66)
    ctx.line_to(ix + iw*0.80, iy + ih*0.50)
    ctx.line_to(ix + iw + 10, iy + ih*0.70)
    ctx.line_to(ix + iw + 10, iy + ih)
    ctx.close_path(); ctx.set_source_rgba(*hexc(scene['m1'])); ctx.fill()
    # sníh na vrcholu
    ctx.move_to(ix + iw*0.36, iy + ih*0.38)
    ctx.line_to(ix + iw*0.29, iy + ih*0.46)
    ctx.line_to(ix + iw*0.34, iy + ih*0.45)
    ctx.line_to(ix + iw*0.37, iy + ih*0.49)
    ctx.line_to(ix + iw*0.42, iy + ih*0.45)
    ctx.close_path(); ctx.set_source_rgba(1, 1, 1, 0.9); ctx.fill()
    # kopce vpředu
    ctx.move_to(ix - 10, iy + ih)
    ctx.line_to(ix - 10, iy + ih*0.80)
    ctx.curve_to(ix + iw*0.25, iy + ih*0.66, ix + iw*0.55, iy + ih*0.90, ix + iw + 10, iy + ih*0.74)
    ctx.line_to(ix + iw + 10, iy + ih)
    ctx.close_path(); ctx.set_source_rgba(*hexc(scene['m2'])); ctx.fill()
    if dim < 1:
        ctx.rectangle(ix, iy, iw, ih); ctx.set_source_rgba(1, 1, 1, 1-dim); ctx.paint()
    ctx.restore()
    ctx.restore()

def badge(ctx, cx, cy, r, kind):
    for i in range(8):
        ctx.arc(cx, cy + 8, r + 2 + i*2, 0, 2*math.pi); ctx.set_source_rgba(0,0,0,0.04); ctx.fill()
    ctx.arc(cx, cy, r + 12, 0, 2*math.pi); ctx.set_source_rgba(1,1,1,1); ctx.fill()
    if kind == 'check':
        g = cairo.LinearGradient(cx, cy - r, cx, cy + r)
        g.add_color_stop_rgba(0, *hexc('#3DDC84')); g.add_color_stop_rgba(1, *hexc('#1FA855'))
        ctx.arc(cx, cy, r, 0, 2*math.pi); ctx.set_source(g); ctx.fill()
        ctx.set_line_width(r*0.24); ctx.set_line_cap(cairo.LINE_CAP_ROUND); ctx.set_line_join(cairo.LINE_JOIN_ROUND)
        ctx.move_to(cx - r*0.45, cy + r*0.02); ctx.line_to(cx - r*0.12, cy + r*0.36); ctx.line_to(cx + r*0.48, cy - r*0.32)
        ctx.set_source_rgba(1,1,1,1); ctx.stroke()
    elif kind == 'equal':
        g = cairo.LinearGradient(cx, cy - r, cx, cy + r)
        g.add_color_stop_rgba(0, *hexc('#FFB340')); g.add_color_stop_rgba(1, *hexc('#FF8A00'))
        ctx.arc(cx, cy, r, 0, 2*math.pi); ctx.set_source(g); ctx.fill()
        ctx.set_line_width(r*0.2); ctx.set_line_cap(cairo.LINE_CAP_ROUND)
        for dy in (-r*0.2, r*0.2):
            ctx.move_to(cx - r*0.42, cy + dy); ctx.line_to(cx + r*0.42, cy + dy)
        ctx.set_source_rgba(1,1,1,1); ctx.stroke()

def magnifier(ctx, cx, cy, r):
    ctx.save()
    ctx.set_line_cap(cairo.LINE_CAP_ROUND)
    # stín
    ctx.set_source_rgba(0,0,0,0.25); ctx.set_line_width(r*0.42)
    ctx.move_to(cx + r*0.75, cy + r*0.75 + 10); ctx.line_to(cx + r*1.6, cy + r*1.6 + 10); ctx.stroke()
    ctx.set_source_rgba(*hexc('#2B2D42')); ctx.set_line_width(r*0.40)
    ctx.move_to(cx + r*0.75, cy + r*0.75); ctx.line_to(cx + r*1.6, cy + r*1.6); ctx.stroke()
    ctx.arc(cx, cy, r, 0, 2*math.pi); ctx.set_source_rgba(1,1,1,0.35); ctx.fill_preserve()
    ctx.set_source_rgba(1,1,1,1); ctx.set_line_width(r*0.26); ctx.stroke()
    ctx.arc(cx - r*0.25, cy - r*0.25, r*0.45, math.pi*1.05, math.pi*1.45)
    ctx.set_source_rgba(1,1,1,0.9); ctx.set_line_width(r*0.1); ctx.stroke()
    ctx.restore()

DAY = dict(sky=[(0,'#5AB8FF'),(1,'#C9ECFF')], sun='#FFD43B', m1='#4F7CAC', m2='#3FB56B')
DAY2 = dict(sky=[(0,'#4AA9F5'),(1,'#BFE6FF')], sun='#FFD43B', m1='#4A74A3', m2='#36A862')
SUNSET = dict(sky=[(0,'#FF8A65'),(1,'#FFD59E')], sun='#FFF3B0', m1='#7B4F9E', m2='#E0607E')

def render(variant, path, size=1024):
    surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, size, size)
    ctx = cairo.Context(surf)
    ctx.scale(size/S, size/S)
    m = 100; body = S - 2*m; rad = 185
    # stín ikony
    for i in range(12):
        g = i*2.5
        squircle(ctx, m - g/2, m - g/2 + 14, body + g, body + g, rad + g/2)
        ctx.set_source_rgba(0,0,0,0.022); ctx.fill()
    squircle(ctx, m, m, body, body, rad)
    bg = cairo.LinearGradient(0, m, 0, m + body)
    if variant == 'C':
        bg.add_color_stop_rgba(0, *hexc('#FF9A5A')); bg.add_color_stop_rgba(1, *hexc('#C2386B'))
    else:
        bg.add_color_stop_rgba(0, *hexc('#4C6FFF')); bg.add_color_stop_rgba(1, *hexc('#2A2E8F'))
    ctx.set_source(bg); ctx.fill_preserve()
    # jemný lesk nahoře
    gl = cairo.LinearGradient(0, m, 0, m + body*0.5)
    gl.add_color_stop_rgba(0, 1,1,1,0.18); gl.add_color_stop_rgba(1, 1,1,1,0)
    ctx.set_source(gl); ctx.fill()

    if variant == 'A':
        photo(ctx, 455, 470, 470, 380, -11, DAY2, sun_x=0.70, dim=0.82)
        photo(ctx, 572, 560, 470, 380, 6, DAY, sun_x=0.72)
        badge(ctx, 760, 716, 74, 'check')
    elif variant == 'B':
        photo(ctx, 395, 480, 400, 330, -8, DAY2, sun_x=0.70)
        photo(ctx, 630, 545, 400, 330, 8, DAY, sun_x=0.72)
        magnifier(ctx, 520, 690, 80)
    elif variant == 'C':
        photo(ctx, 455, 470, 470, 380, -11, SUNSET, sun_x=0.68, dim=0.82)
        photo(ctx, 572, 560, 470, 380, 6, SUNSET, sun_x=0.72)
        badge(ctx, 760, 716, 74, 'equal')
    surf.write_to_png(path)

if __name__ == '__main__':
    for v in 'ABC':
        render(v, f'icon_{v}.png')
