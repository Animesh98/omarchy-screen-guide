// The two things the guide can't do from QML: move the real pointer, and notice
// that the screen changed without polling it.
//
//   helper move   X Y            glide there; exits 4 if the user moves the mouse
//   helper click|right|double    press where the pointer is
//   helper drag   X Y X2 Y2      press, glide, release; lets go if the user moves
//   helper scroll up|down        three notches
//   helper watch  OUTPUT OX OY OW OH SKIP BX BY BW BH TYPING
//        waits until the screen differs from how it looks now and has settled.
//        TYPING is 1 if the target is a field to fill in, which is done when
//        the user stops typing.
//        Prints "moving" when it starts to change and "changed" at the end.
//   helper settle OUTPUT         start it before a click: waits until the screen
//        has reacted and is still (4 s at most)
//
// Positions are Hyprland's global logical pixels. The compositor only sends a
// frame when something was drawn, so watching a still screen costs next to nothing.
#define _GNU_SOURCE
#include <errno.h>
#include <math.h>
#include <poll.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include "screencopy.h"
#include "virtual-pointer.h"

#define COLS 64
#define ROWS 36
#define MAX_OUTPUTS 8

static struct wl_display *display;
static struct wl_shm *shm;
static struct zwlr_virtual_pointer_manager_v1 *pointers;
static struct zwlr_screencopy_manager_v1 *copier;
static struct output { struct wl_output *wl; char name[64]; } outputs[MAX_OUTPUTS];
static int output_count;

static long now_ms(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec * 1000L + t.tv_nsec / 1000000;
}

static void die(const char *why) { fprintf(stderr, "helper: %s\n", why); exit(2); }

// ---- Wayland globals ----

static void o_geometry(void *d, struct wl_output *o, int x, int y, int w, int h, int s, const char *a, const char *b, int t) {}
static void o_mode(void *d, struct wl_output *o, uint32_t f, int w, int h, int r) {}
static void o_done(void *d, struct wl_output *o) {}
static void o_scale(void *d, struct wl_output *o, int s) {}
static void o_name(void *d, struct wl_output *o, const char *n) { snprintf(((struct output *)d)->name, 64, "%s", n); }
static void o_description(void *d, struct wl_output *o, const char *n) {}
static const struct wl_output_listener output_listener = { o_geometry, o_mode, o_done, o_scale, o_name, o_description };

static void on_global(void *d, struct wl_registry *r, uint32_t id, const char *name, uint32_t version) {
  if (!strcmp(name, wl_shm_interface.name)) shm = wl_registry_bind(r, id, &wl_shm_interface, 1);
  else if (!strcmp(name, zwlr_virtual_pointer_manager_v1_interface.name)) pointers = wl_registry_bind(r, id, &zwlr_virtual_pointer_manager_v1_interface, 1);
  else if (!strcmp(name, zwlr_screencopy_manager_v1_interface.name) && version >= 2) copier = wl_registry_bind(r, id, &zwlr_screencopy_manager_v1_interface, 2);
  else if (!strcmp(name, wl_output_interface.name) && version >= 4 && output_count < MAX_OUTPUTS) {
    struct output *o = &outputs[output_count++];
    o->wl = wl_registry_bind(r, id, &wl_output_interface, 4);
    wl_output_add_listener(o->wl, &output_listener, o);
  }
}
static void on_global_remove(void *d, struct wl_registry *r, uint32_t id) {}
static const struct wl_registry_listener registry_listener = { on_global, on_global_remove };

// ---- Hyprland ----

static bool hyprland(const char *request, char *reply, size_t size) {
  const char *dir = getenv("XDG_RUNTIME_DIR"), *sig = getenv("HYPRLAND_INSTANCE_SIGNATURE");
  if (!dir || !sig) return false;
  struct sockaddr_un addr = { .sun_family = AF_UNIX };
  if (snprintf(addr.sun_path, sizeof addr.sun_path, "%s/hypr/%s/.socket.sock", dir, sig) >= (int)sizeof addr.sun_path) return false;
  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) return false;
  struct timeval limit = { .tv_usec = 200000 };
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof limit);
  bool ok = !connect(fd, (struct sockaddr *)&addr, sizeof addr) && write(fd, request, strlen(request)) > 0;
  size_t used = 0;
  while (ok && used < size - 1) {
    ssize_t n = read(fd, reply + used, size - 1 - used);
    if (n <= 0) break;
    used += n;
  }
  reply[used] = 0;
  close(fd);
  return ok && used > 0;
}

static bool cursor_at(double *x, double *y) {
  char reply[64];
  return hyprland("cursorpos", reply, sizeof reply) && sscanf(reply, "%lf, %lf", x, y) == 2;
}

// ---- Pointer ----

static struct zwlr_virtual_pointer_v1 *pointer;

static void frame(void) {
  zwlr_virtual_pointer_v1_frame(pointer);
  if (wl_display_roundtrip(display) < 0) die("the desktop closed the connection");
}

static void button(uint32_t code, bool down) {
  zwlr_virtual_pointer_v1_button(pointer, now_ms(), code, down);
  frame();
}

static void click(uint32_t code) {
  button(code, true);
  usleep(45000);
  button(code, false);
}

// A hand that has just clicked a button is still moving a little. Wait for it
// to come to rest, for up to a second and a half.
static void wait_for_rest(void) {
  double x, y, lx, ly;
  if (!cursor_at(&lx, &ly)) die("can't read the pointer position");
  long end = now_ms() + 1500, still = now_ms();
  while (now_ms() < end && now_ms() - still < 120) {
    usleep(20000);
    if (!cursor_at(&x, &y)) return;
    if (hypot(x - lx, y - ly) > 1) still = now_ms();
    lx = x; ly = y;
  }
}

// Moves in small relative steps, looking where the pointer really is after each
// one and steering from there. A bump is corrected. A pull of more than 90
// pixels in all is someone taking the mouse back, and the hand wins.
static bool glide(double tx, double ty) {
  double x, y, pulled = 0;
  if (!cursor_at(&x, &y)) die("can't read the pointer position");
  double sx = x, sy = y, offx = 0, offy = 0;
  int steps = (int)fmin(48, fmax(6, hypot(tx - x, ty - y) / 14));
  for (int i = 1; i <= steps + 4; i++) {
    double t = fmin(1, (double)i / steps), eased = 1 - pow(1 - t, 3);
    // What is left of the bumps fades out towards the target.
    double nx = sx + (tx - sx) * eased + offx * (1 - t), ny = sy + (ty - sy) * eased + offy * (1 - t);
    zwlr_virtual_pointer_v1_motion(pointer, now_ms(), wl_fixed_from_double(nx - x), wl_fixed_from_double(ny - y));
    frame();
    if (!cursor_at(&x, &y)) return false;
    double ex = x - nx, ey = y - ny;
    if (hypot(ex, ey) > 1.5) { pulled += hypot(ex, ey); offx += ex; offy += ey; }
    if (pulled > 90) return false;
    if (i >= steps && hypot(x - tx, y - ty) <= 2) break;
    usleep(8000);
  }
  return hypot(x - tx, y - ty) <= 6;
}

// ---- Screen ----

static struct { uint32_t format, width, height, stride; int state; struct wl_buffer *buffer; uint8_t *data; size_t size; } shot;

static void f_buffer(void *d, struct zwlr_screencopy_frame_v1 *f, uint32_t format, uint32_t w, uint32_t h, uint32_t stride) {
  if (shot.buffer && (shot.width != w || shot.height != h || shot.stride != stride)) die("the screen changed size");
  shot.format = format; shot.width = w; shot.height = h; shot.stride = stride;
  shot.state = 1;
}
static void f_flags(void *d, struct zwlr_screencopy_frame_v1 *f, uint32_t flags) {}
static void f_ready(void *d, struct zwlr_screencopy_frame_v1 *f, uint32_t a, uint32_t b, uint32_t c) { shot.state = 2; }
static void f_failed(void *d, struct zwlr_screencopy_frame_v1 *f) { shot.state = -1; }
static void f_damage(void *d, struct zwlr_screencopy_frame_v1 *f, uint32_t x, uint32_t y, uint32_t w, uint32_t h) {}
static const struct zwlr_screencopy_frame_v1_listener frame_listener = { f_buffer, f_flags, f_ready, f_failed, f_damage };

static struct zwlr_screencopy_frame_v1 *pending;

// Asks for the next frame in which something was drawn (or the current one).
static void request(struct wl_output *output, bool damaged) {
  shot.state = 0;
  pending = zwlr_screencopy_manager_v1_capture_output(copier, 0, output);
  zwlr_screencopy_frame_v1_add_listener(pending, &frame_listener, NULL);
  while (shot.state == 0) if (wl_display_roundtrip(display) < 0) die("the desktop closed the connection");
  if (shot.state < 0) die("can't read the screen");
  if (!shot.buffer) {
    shot.size = (size_t)shot.stride * shot.height;
    int fd = memfd_create("assist", MFD_CLOEXEC);
    if (fd < 0 || ftruncate(fd, shot.size)) die("no memory");
    shot.data = mmap(NULL, shot.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (shot.data == MAP_FAILED) die("no memory");
    struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, shot.size);
    shot.buffer = wl_shm_pool_create_buffer(pool, 0, shot.width, shot.height, shot.stride, shot.format);
    wl_shm_pool_destroy(pool);
    close(fd);
  }
  if (damaged) zwlr_screencopy_frame_v1_copy_with_damage(pending, shot.buffer);
  else zwlr_screencopy_frame_v1_copy(pending, shot.buffer);
  wl_display_flush(display);
}

// Waits for the frame asked for. False if nothing was drawn in that time.
static bool arrived(int timeout) {
  long end = now_ms() + timeout;
  while (shot.state == 1) {
    while (wl_display_prepare_read(display)) wl_display_dispatch_pending(display);
    if (shot.state != 1) { wl_display_cancel_read(display); break; }
    wl_display_flush(display);
    struct pollfd p = { wl_display_get_fd(display), POLLIN, 0 };
    long left = end - now_ms();
    if (left <= 0 || poll(&p, 1, left) <= 0) { wl_display_cancel_read(display); return false; }
    if (wl_display_read_events(display) < 0) die("the desktop closed the connection");
    wl_display_dispatch_pending(display);
  }
  if (shot.state < 0) die("can't read the screen");
  zwlr_screencopy_frame_v1_destroy(pending);
  pending = NULL;
  return true;
}

typedef uint8_t Grid[ROWS][COLS];

// A coarse picture of the frame: the average of 6x6 spread-out pixels per cell.
static void shrink(Grid out) {
  for (int r = 0; r < ROWS; r++) for (int c = 0; c < COLS; c++) {
    unsigned sum = 0;
    for (int j = 0; j < 6; j++) for (int i = 0; i < 6; i++) {
      size_t y = ((r * 6 + j) * 2 + 1) * shot.height / (ROWS * 12), x = ((c * 6 + i) * 2 + 1) * shot.width / (COLS * 12);
      uint8_t *p = shot.data + y * shot.stride + x * 4;
      sum += p[0] + 2 * p[1] + p[2];
    }
    out[r][c] = sum / 144;
  }
}

static int differing(Grid a, Grid b, int top) {
  int n = 0;
  for (int r = top; r < ROWS; r++) for (int c = 0; c < COLS; c++) if (abs(a[r][c] - b[r][c]) > 6) n++;
  return n;
}

#define SETTLED 10   // cells: a blinking cursor or a ticking clock
#define CHANGED 34   // cells: about 1.5% of the screen

// The target itself, pixel by pixel: a ticked box or the outline of a focused
// field is far too small to show in the coarse picture.
static int tx0, ty0, tw, th;
static void crop(uint32_t *out) {
  for (int y = 0; y < th; y++) memcpy(out + (size_t)y * tw, shot.data + (size_t)(ty0 + y) * shot.stride + (size_t)tx0 * 4, (size_t)tw * 4);
}
static int apart(const uint32_t *a, const uint32_t *b) {
  int n = 0;
  for (size_t i = 0; i < (size_t)tw * th; i++) {
    uint32_t p = a[i], q = b[i];
    int d = abs((int)(p & 255) - (int)(q & 255)) + abs((int)(p >> 8 & 255) - (int)(q >> 8 & 255)) + abs((int)(p >> 16 & 255) - (int)(q >> 16 & 255));
    if (d > 60) n++;
  }
  return n;
}

static int watch(struct wl_output *output, char **a) {
  double ox = atof(a[0]), oy = atof(a[1]), ow = atof(a[2]), oh = atof(a[3]), skip = atof(a[4]);
  double bx = atof(a[5]), by = atof(a[6]), bw = atof(a[7]), bh = atof(a[8]);
  if (ow <= 0 || oh <= 0) die("bad screen size");
  bool filling = atoi(a[9]);
  int top = (int)ceil(skip / oh * ROWS);
  Grid before, last, next, arrival;
  request(output, false);
  if (!arrived(2000)) die("can't read the screen");
  shrink(before);
  memcpy(last, before, sizeof last);

  double scale = shot.width / ow;
  uint32_t *first = NULL, *settled = NULL, *was = NULL, *is = NULL;
  if (bw > 0) {
    tx0 = fmax(0, (bx - ox - 4) * scale); ty0 = fmax(0, (by - oy - 4) * scale);
    tw = fmin(shot.width, (bx - ox + bw + 4) * scale) - tx0; th = fmin(shot.height, (by - oy + bh + 4) * scale) - ty0;
    if (tw > 0 && th > 0) {
      size_t size = (size_t)tw * th * 4;
      first = malloc(size); settled = malloc(size); was = malloc(size); is = malloc(size);
      if (!first || !settled || !was || !is) die("out of memory");
      crop(first);
      memcpy(settled, first, size); memcpy(was, first, size); memcpy(is, first, size);
    }
  }
  // More than a blinking text cursor, less than a tick.
  int small = 34 * scale * scale;

  request(output, true);
  bool moving = false, hovered = false;
  long touched = now_ms(), entered = 0, until = now_ms() + 10 * 60 * 1000;
  while (now_ms() < until) {
    // Four times a second is enough to know when the pointer reached the target.
    bool drawn = arrived(250);
    double x, y;
    bool inside = bw > 0 && cursor_at(&x, &y) && x >= bx - 2 && x <= bx + bw + 2 && y >= by - 2 && y <= by + bh + 2;
    long now = now_ms();
    if (!inside) { entered = 0; hovered = false; }
    else if (!entered) entered = now;
    if (drawn) {
      shrink(next);
      if (is) {
        crop(is);
        if (apart(was, is) > small * 2 / 3) touched = now;
        memcpy(was, is, (size_t)tw * th * 4);
      }
      usleep(100000);
      request(output, true);
    } else memcpy(next, last, sizeof next);
    bool still = differing(last, next, top) <= SETTLED;
    int total = differing(before, next, top);
    memcpy(last, next, sizeof last);
    if (total >= CHANGED && !moving) { moving = true; puts("moving"); fflush(stdout); }
    if (!still) continue;
    if (total >= CHANGED) { puts("changed"); return 0; }
    if (!is) continue;
    // A small change counts if it is at the target: a ticked box, a filled field.
    if (filling) {
      if (apart(first, is) > small && now - touched > 1200) { puts("changed"); return 0; }
      continue;
    }
    // Buttons light up as the pointer arrives. What they look like then is the
    // new normal, and the next change is the click.
    if (inside && !hovered) {
      if (now - entered < 300) continue;
      memcpy(settled, is, (size_t)tw * th * 4);
      memcpy(arrival, next, sizeof arrival);
      hovered = true;
    }
    // With the pointer on the target, a smaller change elsewhere counts too.
    if (inside && differing(arrival, next, top) > SETTLED && now - touched > 200) { puts("changed"); return 0; }
    if (apart(inside ? settled : first, is) > small && now - touched > 200) { puts("changed"); return 0; }
  }
  return 3;
}

// Started just before a click or a key. Pages take a moment to react, so first
// wait for the screen to change, then for it to come to rest: looking sooner
// would only show the old page. Prints "ready" once it knows the screen before.
static int settle(struct wl_output *output) {
  Grid before, last, next;
  request(output, false);
  if (!arrived(1000)) return 0;
  shrink(before);
  memcpy(last, before, sizeof last);
  puts("ready");
  fflush(stdout);
  long start = now_ms(), quiet = start;
  request(output, true);
  for (;;) {
    bool drawn = arrived(120);
    long now = now_ms(), gone = now - start;
    if (drawn) {
      shrink(next);
      if (differing(last, next, 0) > SETTLED) quiet = now;
      memcpy(last, next, sizeof last);
      usleep(40000);
      request(output, true);
    }
    int total = differing(before, last, 0);
    bool rest = now - quiet >= 260;
    if (gone > 4000) return 0;
    if (total >= CHANGED ? rest && gone > 300 : (total > 0 ? rest && gone > 750 : gone > 1600)) return 0;
  }
}

int main(int argc, char **argv) {
  if (argc < 2) die("no command");
  const char *what = argv[1];
  display = wl_display_connect(NULL);
  if (!display) die("no Wayland display");
  wl_registry_add_listener(wl_display_get_registry(display), &registry_listener, NULL);
  wl_display_roundtrip(display);
  wl_display_roundtrip(display);

  bool watching = !strcmp(what, "watch") && argc == 13, settling = !strcmp(what, "settle") && argc == 3;
  if (watching || settling) {
    if (!copier || !shm) die("the desktop can't share frames");
    struct wl_output *output = NULL;
    for (int i = 0; i < output_count; i++) if (!strcmp(outputs[i].name, argv[2])) output = outputs[i].wl;
    if (!output) die("no such screen");
    return watching ? watch(output, argv + 3) : settle(output);
  }

  if (!pointers) die("the desktop won't let programs move the pointer");
  pointer = zwlr_virtual_pointer_manager_v1_create_virtual_pointer(pointers, NULL);
  wl_display_roundtrip(display);
  int result = 0;
  if (!strcmp(what, "move") || !strcmp(what, "drag")) wait_for_rest();
  if (!strcmp(what, "move") && argc == 4) result = glide(atof(argv[2]), atof(argv[3])) ? 0 : 4;
  else if (!strcmp(what, "click")) click(272);
  else if (!strcmp(what, "right")) click(273);
  else if (!strcmp(what, "double")) { click(272); usleep(70000); click(272); }
  else if (!strcmp(what, "drag") && argc == 6) {
    if (!glide(atof(argv[2]), atof(argv[3]))) result = 4;
    else {
      button(272, true);
      usleep(90000);
      if (!glide(atof(argv[4]), atof(argv[5]))) result = 4;
      usleep(90000);
      button(272, false);
    }
  } else if (!strcmp(what, "scroll") && argc == 3) {
    int sign = strcmp(argv[2], "up") ? 1 : -1;
    for (int i = 0; i < 3; i++) {
      zwlr_virtual_pointer_v1_axis(pointer, now_ms(), 0, wl_fixed_from_int(sign * 45));
      frame();
      usleep(25000);
    }
  } else die("unknown command");
  zwlr_virtual_pointer_v1_destroy(pointer);
  wl_display_roundtrip(display);
  return result;
}
