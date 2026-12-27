#include <linux/module.h>
#include <linux/version.h>
#include <linux/spi/spi.h>
#include <linux/of.h>
#include <linux/backlight.h>
#include <linux/kthread.h>
#include <linux/delay.h>

#include <drm/drm_atomic.h>
#include <drm/drm_atomic_helper.h>
#include <drm/drm_drv.h>
#include <drm/drm_fb_dma_helper.h>
#include <drm/drm_fb_helper.h>
#include <drm/drm_framebuffer.h>
#include <drm/drm_gem_shmem_helper.h>
#include <drm/drm_fbdev_shmem.h>
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 15, 0)
#include <drm/clients/drm_client_setup.h>	/* header moved under clients/ in 6.15 */
#elif LINUX_VERSION_CODE >= KERNEL_VERSION(6, 13, 0)
#include <drm/drm_client_setup.h>
#endif
#include <drm/drm_gem_framebuffer_helper.h>
#include <drm/drm_managed.h>
#include <drm/drm_modeset_helper.h>
#include <drm/drm_probe_helper.h>
#include <drm/drm_vblank.h>
#include <drm/drm_fourcc.h>

#define DRIVER_NAME "cube-fpga-rpispi"
#define DRIVER_DESC "Cube 2.0 DRM Driver over SPI"
#define DRIVER_DATE "2026"
#define DRIVER_MAJOR 2
#define DRIVER_MINOR 1

#define CUBE_WIDTH 384
#define CUBE_HEIGHT 64

#define FPGA_LOGICAL_WIDTH 192
#define FPGA_LOGICAL_HEIGHT 128

#define CMD_LINE_DATA 0x80
#define CMD_LINE_FLUSH 0x03
#define CMD_FRAME_SWAP 0x04
#define CMD_BRIGHTNESS 0x10
#define CMD_FRAME_STREAM 0xA0

#define ROW_PIXEL_BYTES (FPGA_LOGICAL_WIDTH * 2)

/*
 * SPI Protocol per the FPGA `spi_simple.v` and `vstream.v`:
 * - A transfer is a single continuous CS-low period.
 * - The *first byte* of the transfer is latched as the "address" (`sb_addr`).
 * - All subsequent bytes in the same transfer are "data" (`sb_data`).
 * 
 * To write line data:
 * - Start a transfer. Send 0x80 (sb_addr = 0x80).
 * - Send all pixel bytes for that line.
 * - End transfer (CS goes high).
 *
 * To flush a line (store and swap):
 * - Start a transfer. Send 0x03 (sb_addr = 0x03).
 * - Send 1 byte containing the row index `y` (sb_data = y).
 * - End transfer.
 *
 * To swap frames:
 * - Start a transfer. Send 0x04 (sb_addr = 0x04).
 * - Send 1 dummy byte (sb_data = 0x00).
 * - End transfer.
 *
 * Since we need to toggle CS between these commands, we must use multiple
 * spi_transfers within the spi_message, ensuring cs_change is handled.
 */
#define ROW_BUFFER_SIZE (1 + ROW_PIXEL_BYTES + 2) /* 1 cmd + pixels, 1 cmd + 1 index */
#define TOTAL_SPI_BUFFER_SIZE ((FPGA_LOGICAL_HEIGHT * ROW_BUFFER_SIZE) + 2 + 2)

#define NUM_PANELS 6
#define PANEL_SIZE 64

static unsigned int panel_map[NUM_PANELS] = {0, 1, 2, 3, 4, 5};
static unsigned int panel_rot[NUM_PANELS] = {0, 0, 0, 0, 0, 0};

module_param_array(panel_map, uint, NULL, 0444);
MODULE_PARM_DESC(panel_map, "Panel slot mapping: 6 values, panel_map[phys]=DRM_slot (0-5)");
module_param_array(panel_rot, uint, NULL, 0444);
MODULE_PARM_DESC(panel_rot, "Panel rotation CW in degrees: 6 values, each 0/90/180/270");

struct cube_fpga {
	struct drm_device drm;
	struct drm_plane primary_plane;
	struct drm_crtc crtc;
	struct drm_encoder encoder;
	struct drm_connector connector;

	struct spi_device *spi;
	u8 *spi_buffer;
	struct spi_transfer *spi_xfers;
	struct spi_message spi_msg;

	struct kthread_worker *worker;
	struct kthread_work commit_work;

	struct drm_pending_vblank_event *pending_event;
	struct drm_framebuffer *pending_fb;

	spinlock_t state_lock;

	struct backlight_device *bl_dev;

	struct drm_property *prop_bitstream_version;
	struct drm_property *prop_spi_error_count;
	struct drm_property *prop_last_frame_replaced;

	u64 spi_error_count;
	bool last_frame_replaced;
};

#define to_cube_fpga(x) container_of(x, struct cube_fpga, drm)

/* Panel Parameter Validation */
static int cube_validate_panel_params(struct device *dev)
{
	int i;

	for (i = 0; i < NUM_PANELS; i++) {
		if (panel_map[i] >= NUM_PANELS) {
			dev_err(dev, "panel_map[%d]=%u out of range (0-%d)\n",
				i, panel_map[i], NUM_PANELS - 1);
			return -EINVAL;
		}
		if (panel_rot[i] != 0 && panel_rot[i] != 90 &&
		    panel_rot[i] != 180 && panel_rot[i] != 270) {
			dev_err(dev, "panel_rot[%d]=%u invalid (use 0/90/180/270)\n",
				i, panel_rot[i]);
			return -EINVAL;
		}
	}
	return 0;
}

/* Hardware Communication */
static unsigned int cs_ns = 500;
module_param(cs_ns, uint, 0444);
MODULE_PARM_DESC(cs_ns, "Chip-select pause between transfers, ns");

/* Status byte from the FPGA: bit0 row ready, bit1 frame ready, bits 7:2 row error count. */
static unsigned int fpga_status;
module_param(fpga_status, uint, 0444);
static unsigned long fpga_row_errors;
module_param(fpga_row_errors, ulong, 0444);

static int cube_poll_vsync(struct cube_fpga *cube)
{
	u8 tx[2] = { 0x00, 0x00 };
	u8 rx[2] = { 0x00, 0x00 };
	struct spi_transfer t = {
		.tx_buf = tx,
		.rx_buf = rx,
		.len = 2,
	};
	struct spi_message m;
	unsigned long timeout = jiffies + msecs_to_jiffies(20);
	int ret;

	while (time_before(jiffies, timeout)) {
		spi_message_init(&m);
		spi_message_add_tail(&t, &m);

		ret = spi_sync(cube->spi, &m);
		if (ret)
			return ret;

		if ((rx[0] | rx[1]) & 0x02) {
			static int last = -1;
			int count = rx[1] >> 2;

			fpga_status = rx[1];
			if (last >= 0)
				fpga_row_errors += (count - last) & 0x3f;
			last = count;
			return 0;
		}

		usleep_range(100, 500);
	}

	return -ETIMEDOUT;
}

/* Needs a bitstream that knows CMD_BRIGHTNESS. */
static bool hw_dim = true;
module_param(hw_dim, bool, 0444);
MODULE_PARM_DESC(hw_dim, "Let the FPGA apply brightness instead of scaling pixels");

/* Needs a bitstream that knows CMD_FRAME_STREAM. Switchable while running. */
static bool single_xfer;
module_param(single_xfer, bool, 0644);
MODULE_PARM_DESC(single_xfer, "Send each frame's pixels as one transfer");

static void cube_populate_spi_buffer(struct cube_fpga *cube, struct drm_framebuffer *fb)
{
	struct iosys_map map;
	u8 *dst = cube->spi_buffer;
	struct spi_transfer *xfer = cube->spi_xfers;
	const void *vaddr;
	const u8 *src_line;
	int y;
	int brightness = 255;
	u8 level = 255;
	bool stream = READ_ONCE(single_xfer);

	if (!fb) return;

	if (drm_gem_fb_vmap(fb, &map, NULL))
		return;

	vaddr = map.vaddr;

	if (cube->bl_dev) {
		brightness = cube->bl_dev->props.brightness;
		if (cube->bl_dev->props.power != FB_BLANK_UNBLANK ||
		    cube->bl_dev->props.state & (BL_CORE_SUSPENDED | BL_CORE_FBBLANK)) {
			brightness = 0;
		}
	}

	if (hw_dim) {
		/*
		 * The FPGA scales LED on-time, after its gamma 2.0 table.
		 * Square the value so a setting looks the same as before.
		 */
		if (brightness)
			level = max(1, DIV_ROUND_CLOSEST(brightness * brightness, 255));
		else
			level = 0;
		brightness = 255; /* send the pixels unscaled */
	}

	spi_message_init(&cube->spi_msg);

	if (stream) {
		/* One transfer for all rows; the FPGA counts them itself */
		xfer->tx_buf = dst;
		xfer->len = 1 + FPGA_LOGICAL_HEIGHT * ROW_PIXEL_BYTES;
		xfer->cs_change = 1;
		xfer->cs_change_delay.value = cs_ns;
		xfer->cs_change_delay.unit = SPI_DELAY_UNIT_NSECS;
		spi_message_add_tail(xfer, &cube->spi_msg);
		xfer++;

		*dst++ = CMD_FRAME_STREAM;
	}

	for (y = 0; y < FPGA_LOGICAL_HEIGHT; y++) {
		/* Transfer 1: Line Data (CS Low -> CMD -> Pixels -> CS High) */
		if (!stream) {
			xfer->tx_buf = dst;
			xfer->len = 1 + ROW_PIXEL_BYTES;
			xfer->cs_change = 1;
			xfer->cs_change_delay.value = cs_ns;
			xfer->cs_change_delay.unit = SPI_DELAY_UNIT_NSECS;
			spi_message_add_tail(xfer, &cube->spi_msg);
			xfer++;

			*dst++ = CMD_LINE_DATA;
		}

		{
			int chain_row = (y < PANEL_SIZE) ? y : y - PANEL_SIZE;
			int chain_base = (y < PANEL_SIZE) ? 0 : 3;
			int panel_pos, panel_col;

			for (panel_pos = 0; panel_pos < 3; panel_pos++) {
				int phys = chain_base + panel_pos;
				int slot = panel_map[phys];
				unsigned int rot = panel_rot[phys];
				int slot_x_base = slot * PANEL_SIZE;

				for (panel_col = 0; panel_col < PANEL_SIZE; panel_col++) {
					int src_row, src_col, src_x;

					switch (rot) {
					case 90:
						src_row = PANEL_SIZE - 1 - panel_col;
						src_col = chain_row;
						break;
					case 180:
						src_row = PANEL_SIZE - 1 - chain_row;
						src_col = PANEL_SIZE - 1 - panel_col;
						break;
					case 270:
						src_row = panel_col;
						src_col = PANEL_SIZE - 1 - chain_row;
						break;
					default: /* 0 */
						src_row = chain_row;
						src_col = panel_col;
						break;
					}

					src_x = slot_x_base + src_col;
					if (src_x < fb->width) {
						src_line = vaddr + src_row * fb->pitches[0];
						if (fb->format->format == DRM_FORMAT_XRGB8888) {
							u8 b8 = src_line[src_x * 4 + 0];
							u8 g8 = src_line[src_x * 4 + 1];
							u8 r8 = src_line[src_x * 4 + 2];

							if (brightness == 0) {
								*dst++ = 0x00;
								*dst++ = 0x00;
							} else if (brightness == 255) {
								u8 r5 = r8 >> 3;
								u8 g6 = g8 >> 2;
								u8 b5 = b8 >> 3;
								u16 pixel565 = (r5 << 11) | (g6 << 5) | b5;
								*dst++ = (u8)(pixel565 & 0xFF);
								*dst++ = (u8)(pixel565 >> 8);
							} else {
								u8 r5 = (((u16)r8 * brightness) / 255) >> 3;
								u8 g6 = (((u16)g8 * brightness) / 255) >> 2;
								u8 b5 = (((u16)b8 * brightness) / 255) >> 3;
								u16 pixel565 = (r5 << 11) | (g6 << 5) | b5;
								*dst++ = (u8)(pixel565 & 0xFF);
								*dst++ = (u8)(pixel565 >> 8);
							}
						} else { // DRM_FORMAT_RGB565
							u8 b1 = src_line[src_x * 2 + 0];
							u8 b2 = src_line[src_x * 2 + 1];

							if (brightness == 255) {
								*dst++ = b1;
								*dst++ = b2;
							} else if (brightness == 0) {
								*dst++ = 0x00;
								*dst++ = 0x00;
							} else {
								u16 pixel = b1 | (b2 << 8);
								u8 r = (pixel >> 11) & 0x1F;
								u8 g = (pixel >> 5) & 0x3F;
								u8 b = pixel & 0x1F;

								r = (r * brightness) / 255;
								g = (g * brightness) / 255;
								b = (b * brightness) / 255;

								u16 scaled = (r << 11) | (g << 5) | b;
								*dst++ = (u8)(scaled & 0xFF);
								*dst++ = (u8)(scaled >> 8);
							}
						}
					} else {
						*dst++ = 0x00;
						*dst++ = 0x00;
					}
				}
			}
		}

		if (stream)
			continue;

		/* Transfer 2: Line Flush (CS Low -> CMD -> RowIdx -> CS High) */
		xfer->tx_buf = dst;
		xfer->len = 2;
		xfer->cs_change = 1;
		xfer->cs_change_delay.value = cs_ns;
		xfer->cs_change_delay.unit = SPI_DELAY_UNIT_NSECS;
		spi_message_add_tail(xfer, &cube->spi_msg);
		xfer++;

		*dst++ = CMD_LINE_FLUSH;
		*dst++ = (u8)y;
	}

	if (hw_dim) {
		xfer->tx_buf = dst;
		xfer->len = 2;
		xfer->cs_change = 1;
		xfer->cs_change_delay.value = cs_ns;
		xfer->cs_change_delay.unit = SPI_DELAY_UNIT_NSECS;
		spi_message_add_tail(xfer, &cube->spi_msg);
		xfer++;

		*dst++ = CMD_BRIGHTNESS;
		*dst++ = level;
	}

	/* Transfer 3: Frame Swap (CS Low -> CMD -> Dummy -> CS High) */
	xfer->tx_buf = dst;
	xfer->len = 2;
	xfer->cs_change = 0; /* Last transfer in message doesn't need cs_change */
	spi_message_add_tail(xfer, &cube->spi_msg);

	*dst++ = CMD_FRAME_SWAP;
	*dst++ = 0x00;

	drm_gem_fb_vunmap(fb, &map);
}

static void cube_commit_work_func(struct kthread_work *work)
{
	struct cube_fpga *cube = container_of(work, struct cube_fpga, commit_work);
	struct drm_framebuffer *fb;
	struct drm_pending_vblank_event *event;
	bool replaced;
	int ret;

	spin_lock_irq(&cube->state_lock);
	fb = cube->pending_fb;
	cube->pending_fb = NULL;
	event = cube->pending_event;
	cube->pending_event = NULL;
	replaced = cube->last_frame_replaced;
	cube->last_frame_replaced = false;
	spin_unlock_irq(&cube->state_lock);

	if (!fb)
		return;

	ret = cube_poll_vsync(cube);
	if (ret) {
		cube->spi_error_count++;
		goto out;
	}

	cube_populate_spi_buffer(cube, fb);

	ret = spi_sync(cube->spi, &cube->spi_msg);
	if (ret) {
		cube->spi_error_count++;
	}

out:
	if (event) {
		spin_lock_irq(&cube->drm.event_lock);
		drm_crtc_send_vblank_event(&cube->crtc, event);
		spin_unlock_irq(&cube->drm.event_lock);
	}

	drm_framebuffer_put(fb);

	spin_lock_irq(&cube->state_lock);
	if (cube->pending_fb) {
		kthread_queue_work(cube->worker, &cube->commit_work);
	}
	spin_unlock_irq(&cube->state_lock);
}

/* Atomic Commit Override */
static int cube_atomic_commit(struct drm_device *dev,
			      struct drm_atomic_state *state,
			      bool nonblock)
{
	struct cube_fpga *cube = to_cube_fpga(dev);
	struct drm_crtc_state *crtc_state;
	struct drm_plane_state *plane_state;
	struct drm_framebuffer *new_fb = NULL;
	struct drm_pending_vblank_event *event = NULL;
	struct drm_framebuffer *old_pending_fb = NULL;
	struct drm_pending_vblank_event *old_pending_event = NULL;
	int ret;

	ret = drm_atomic_helper_prepare_planes(dev, state);
	if (ret)
		return ret;

	crtc_state = drm_atomic_get_new_crtc_state(state, &cube->crtc);
	if (crtc_state) {
		event = crtc_state->event;
		crtc_state->event = NULL;
	}

	plane_state = drm_atomic_get_new_plane_state(state, &cube->primary_plane);
	if (plane_state) {
		new_fb = plane_state->fb;
	}

	ret = drm_atomic_helper_swap_state(state, true);
	if (ret) {
		drm_atomic_helper_cleanup_planes(dev, state);
		return ret;
	}

	if (new_fb) {
		drm_framebuffer_get(new_fb);

		spin_lock_irq(&cube->state_lock);

		old_pending_fb = cube->pending_fb;
		old_pending_event = cube->pending_event;

		cube->pending_fb = new_fb;
		cube->pending_event = event;

		if (old_pending_fb) {
			cube->last_frame_replaced = true;
		}

		kthread_queue_work(cube->worker, &cube->commit_work);

		spin_unlock_irq(&cube->state_lock);

		if (old_pending_fb)
			drm_framebuffer_put(old_pending_fb);
		if (old_pending_event) {
			spin_lock_irq(&dev->event_lock);
			drm_crtc_send_vblank_event(&cube->crtc, old_pending_event);
			spin_unlock_irq(&dev->event_lock);
		}
	} else if (event) {
		spin_lock_irq(&dev->event_lock);
		drm_crtc_send_vblank_event(&cube->crtc, event);
		spin_unlock_irq(&dev->event_lock);
	}

	drm_atomic_helper_cleanup_planes(dev, state);

	return 0;
}

/* DRM Pipeline Configuration */
static const struct drm_mode_config_funcs cube_mode_config_funcs = {
	.fb_create = drm_gem_fb_create_with_dirty,
	.atomic_check = drm_atomic_helper_check,
	.atomic_commit = cube_atomic_commit,
};

static const u32 cube_formats[] = {
	DRM_FORMAT_RGB565,
	DRM_FORMAT_XRGB8888,
};

static const struct drm_plane_funcs cube_plane_funcs = {
	.update_plane = drm_atomic_helper_update_plane,
	.disable_plane = drm_atomic_helper_disable_plane,
	.destroy = drm_plane_cleanup,
	.reset = drm_atomic_helper_plane_reset,
	.atomic_duplicate_state = drm_atomic_helper_plane_duplicate_state,
	.atomic_destroy_state = drm_atomic_helper_plane_destroy_state,
};

static int cube_plane_atomic_check(struct drm_plane *plane,
				   struct drm_atomic_state *state)
{
	struct drm_plane_state *new_plane_state = drm_atomic_get_new_plane_state(state, plane);
	struct drm_crtc_state *new_crtc_state;

	if (!new_plane_state->crtc)
		return 0;

	new_crtc_state = drm_atomic_get_new_crtc_state(state, new_plane_state->crtc);

	return drm_atomic_helper_check_plane_state(new_plane_state, new_crtc_state,
						   DRM_PLANE_NO_SCALING,
						   DRM_PLANE_NO_SCALING,
						   false, false);
}

static const struct drm_plane_helper_funcs cube_plane_helper_funcs = {
	.atomic_check = cube_plane_atomic_check,
};

static int cube_crtc_atomic_get_property(struct drm_crtc *crtc,
					 const struct drm_crtc_state *state,
					 struct drm_property *property,
					 uint64_t *val)
{
	struct cube_fpga *cube = to_cube_fpga(crtc->dev);

	if (property == cube->prop_last_frame_replaced) {
		*val = cube->last_frame_replaced;
		return 0;
	}

	return -EINVAL;
}

static const struct drm_crtc_funcs cube_crtc_funcs = {
	.destroy = drm_crtc_cleanup,
	.set_config = drm_atomic_helper_set_config,
	.page_flip = drm_atomic_helper_page_flip,
	.reset = drm_atomic_helper_crtc_reset,
	.atomic_duplicate_state = drm_atomic_helper_crtc_duplicate_state,
	.atomic_destroy_state = drm_atomic_helper_crtc_destroy_state,
	.atomic_get_property = cube_crtc_atomic_get_property,
};

static int cube_crtc_atomic_check(struct drm_crtc *crtc,
				  struct drm_atomic_state *state)
{
	return 0;
}

static void cube_crtc_atomic_enable(struct drm_crtc *crtc,
				    struct drm_atomic_state *state)
{
}

static void cube_crtc_atomic_disable(struct drm_crtc *crtc,
				     struct drm_atomic_state *state)
{
}

static const struct drm_crtc_helper_funcs cube_crtc_helper_funcs = {
	.atomic_check = cube_crtc_atomic_check,
	.atomic_enable = cube_crtc_atomic_enable,
	.atomic_disable = cube_crtc_atomic_disable,
};

static const struct drm_encoder_funcs cube_encoder_funcs = {
	.destroy = drm_encoder_cleanup,
};

static int cube_connector_atomic_get_property(struct drm_connector *connector,
					      const struct drm_connector_state *state,
					      struct drm_property *property,
					      uint64_t *val)
{
	struct cube_fpga *cube = to_cube_fpga(connector->dev);

	if (property == cube->prop_bitstream_version) {
		*val = 1;
		return 0;
	} else if (property == cube->prop_spi_error_count) {
		*val = cube->spi_error_count;
		return 0;
	}

	return -EINVAL;
}

static const struct drm_connector_funcs cube_connector_funcs = {
	.fill_modes = drm_helper_probe_single_connector_modes,
	.destroy = drm_connector_cleanup,
	.reset = drm_atomic_helper_connector_reset,
	.atomic_duplicate_state = drm_atomic_helper_connector_duplicate_state,
	.atomic_destroy_state = drm_atomic_helper_connector_destroy_state,
	.atomic_get_property = cube_connector_atomic_get_property,
};

static int cube_connector_get_modes(struct drm_connector *connector)
{
	struct drm_device *dev = connector->dev;
	struct drm_display_mode *mode;
	int count = 0;

	/* Mode 1: 384x64 (Preferred - full display, fbdev allocates max buffer size) */
	mode = drm_mode_create(dev);
	if (mode) {
		mode->type = DRM_MODE_TYPE_PREFERRED | DRM_MODE_TYPE_DRIVER;
		mode->clock = 35000;
		mode->hdisplay = 384;
		mode->hsync_start = 384;
		mode->hsync_end = 384;
		mode->htotal = 384;
		mode->vdisplay = 64;
		mode->vsync_start = 64;
		mode->vsync_end = 64;
		mode->vtotal = 64;
		drm_mode_set_name(mode);
		drm_mode_probed_add(connector, mode);
		count++;
	}

	/* Mode 2: 256x64 (4-panel console/crop mode) */
	mode = drm_mode_create(dev);
	if (mode) {
		mode->type = DRM_MODE_TYPE_DRIVER;
		mode->clock = 35000;
		mode->hdisplay = 256;
		mode->hsync_start = 256;
		mode->hsync_end = 256;
		mode->htotal = 256;
		mode->vdisplay = 64;
		mode->vsync_start = 64;
		mode->vsync_end = 64;
		mode->vtotal = 64;
		drm_mode_set_name(mode);
		drm_mode_probed_add(connector, mode);
		count++;
	}

	return count;
}

static const struct drm_connector_helper_funcs cube_connector_helper_funcs = {
	.get_modes = cube_connector_get_modes,
};

/* Backlight */
static int cube_bl_update_status(struct backlight_device *bl)
{
	return 0; /* Inline software dimming applied during SPI transfer prep */
}

static int cube_bl_get_brightness(struct backlight_device *bl)
{
	return bl->props.brightness;
}

static const struct backlight_ops cube_bl_ops = {
	.options = BL_CORE_SUSPENDRESUME,
	.update_status = cube_bl_update_status,
	.get_brightness = cube_bl_get_brightness,
};

/* DRM Driver */
DEFINE_DRM_GEM_FOPS(cube_fops);

static const struct drm_driver cube_drm_driver = {
	.driver_features = DRIVER_GEM | DRIVER_MODESET | DRIVER_ATOMIC,
	.name = DRIVER_NAME,
	.desc = DRIVER_DESC,
#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 14, 0)
	.date = DRIVER_DATE,	/* struct drm_driver.date removed in 6.14 */
#endif
	.major = DRIVER_MAJOR,
	.minor = DRIVER_MINOR,
	.fops = &cube_fops,
	DRM_GEM_SHMEM_DRIVER_OPS,
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 13, 0)
	DRM_FBDEV_SHMEM_DRIVER_OPS,	/* sets .fbdev_probe; pairs with drm_client_setup() */
#endif
};

static unsigned int spi_hz;
module_param(spi_hz, uint, 0444);
MODULE_PARM_DESC(spi_hz, "Test override for the SPI clock request (0: device tree)");

static int cube_fpga_probe(struct spi_device *spi)
{
	struct cube_fpga *cube;
	struct drm_device *drm;
	struct backlight_properties bl_props;
	int ret;

	/* Ensure we can allocate DMA buffers for framebuffers */
	ret = dma_coerce_mask_and_coherent(&spi->dev, DMA_BIT_MASK(32));
	if (ret)
		return ret;

	cube = devm_drm_dev_alloc(&spi->dev, &cube_drm_driver, struct cube_fpga, drm);
	if (IS_ERR(cube))
		return PTR_ERR(cube);

	cube->spi = spi;
	drm = &cube->drm;
	spi_set_drvdata(spi, drm);

	/* Configure SPI for the FPGA */
	spi->mode = SPI_MODE_0;
	spi->bits_per_word = 8;
	if (spi_hz)
		spi->max_speed_hz = spi_hz;
	ret = spi_setup(spi);
	if (ret)
		return ret;

	ret = cube_validate_panel_params(&spi->dev);
	if (ret)
		return ret;

	spin_lock_init(&cube->state_lock);

	cube->worker = kthread_create_worker(0, "cube_fpga_worker");
	if (IS_ERR(cube->worker)) {
		ret = PTR_ERR(cube->worker);
		return ret;
	}
	kthread_init_work(&cube->commit_work, cube_commit_work_func);

	/* SPI buffer allocation */
	cube->spi_buffer = devm_kzalloc(&spi->dev, TOTAL_SPI_BUFFER_SIZE, GFP_KERNEL | GFP_DMA);
	if (!cube->spi_buffer)
		return -ENOMEM;

	/* We need 2 transfers per row (Line Data, Line Flush) + 1 for Frame Swap */
	cube->spi_xfers = devm_kcalloc(&spi->dev, (FPGA_LOGICAL_HEIGHT * 2) + 2, sizeof(struct spi_transfer), GFP_KERNEL);
	if (!cube->spi_xfers)
		return -ENOMEM;

	spi_message_init(&cube->spi_msg);

	/* DRM Mode Config */
	drm_mode_config_init(drm);
	drm->mode_config.min_width = 64;
	drm->mode_config.max_width = 384;
	drm->mode_config.min_height = 64;
	drm->mode_config.max_height = 64;
	drm->mode_config.funcs = &cube_mode_config_funcs;

	/* Properties */
	cube->prop_bitstream_version = drm_property_create_range(drm, DRM_MODE_PROP_IMMUTABLE, "BITSTREAM_VERSION", 0, U64_MAX);
	if (!cube->prop_bitstream_version) { ret = -ENOMEM; goto err_config; }

	cube->prop_spi_error_count = drm_property_create_range(drm, DRM_MODE_PROP_IMMUTABLE, "CUBE_SPI_ERROR_COUNT", 0, U64_MAX);
	if (!cube->prop_spi_error_count) { ret = -ENOMEM; goto err_config; }

	cube->prop_last_frame_replaced = drm_property_create_bool(drm, DRM_MODE_PROP_IMMUTABLE, "CUBE_LAST_FRAME_REPLACED");
	if (!cube->prop_last_frame_replaced) { ret = -ENOMEM; goto err_config; }

	/* Pipeline Entities */
	/* We have 1 CRTC, so its mask is BIT(0) */
	ret = drm_universal_plane_init(drm, &cube->primary_plane, BIT(0), &cube_plane_funcs,
				       cube_formats, ARRAY_SIZE(cube_formats),
				       NULL, DRM_PLANE_TYPE_PRIMARY, NULL);
	if (ret) goto err_config;
	drm_plane_helper_add(&cube->primary_plane, &cube_plane_helper_funcs);

	ret = drm_crtc_init_with_planes(drm, &cube->crtc, &cube->primary_plane,
					NULL, &cube_crtc_funcs, NULL);
	if (ret) goto err_config;
	drm_crtc_helper_add(&cube->crtc, &cube_crtc_helper_funcs);
	drm_object_attach_property(&cube->crtc.base, cube->prop_last_frame_replaced, 0);

	ret = drm_encoder_init(drm, &cube->encoder, &cube_encoder_funcs,
			       DRM_MODE_ENCODER_NONE, NULL);
	if (ret) goto err_config;
	cube->encoder.possible_crtcs = BIT(0);

	ret = drm_connector_init(drm, &cube->connector, &cube_connector_funcs,
				 DRM_MODE_CONNECTOR_SPI);
	if (ret) goto err_config;
	drm_connector_helper_add(&cube->connector, &cube_connector_helper_funcs);
	drm_connector_attach_encoder(&cube->connector, &cube->encoder);

	drm_object_attach_property(&cube->connector.base, cube->prop_bitstream_version, 0);
	drm_object_attach_property(&cube->connector.base, cube->prop_spi_error_count, 0);

	drm_mode_config_reset(drm);

	/* Backlight */
	memset(&bl_props, 0, sizeof(bl_props));
	bl_props.type = BACKLIGHT_RAW;
	bl_props.max_brightness = 255;
	cube->bl_dev = devm_backlight_device_register(&spi->dev, "cube", &spi->dev, cube, &cube_bl_ops, &bl_props);
	if (IS_ERR(cube->bl_dev)) {
		ret = PTR_ERR(cube->bl_dev);
		goto err_config;
	}
	cube->bl_dev->props.brightness = 255;

	/* Register DRM Device */
	ret = drm_dev_register(drm, 0);
	if (ret) goto err_config;

	/* fbdev emulation: drm_fbdev_shmem_setup() (≤6.12) was replaced by the
	 * generic drm_client_setup() + the .fbdev_probe driver hook (≥6.13). */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 13, 0)
	drm_client_setup(drm, NULL);
#else
	drm_fbdev_shmem_setup(drm, 16);
#endif

	return 0;

err_config:
	if (cube->worker) {
		kthread_flush_worker(cube->worker);
		kthread_destroy_worker(cube->worker);
	}
	drm_mode_config_cleanup(drm);
	return ret;
}

static void cube_fpga_remove(struct spi_device *spi)
{
	struct drm_device *drm = spi_get_drvdata(spi);
	struct cube_fpga *cube = to_cube_fpga(drm);

	drm_dev_unregister(drm);
	drm_atomic_helper_shutdown(drm);

	if (cube->worker) {
		kthread_flush_worker(cube->worker);
		kthread_destroy_worker(cube->worker);
	}

	if (cube->pending_fb)
		drm_framebuffer_put(cube->pending_fb);
	if (cube->pending_event)
		drm_event_cancel_free(drm, &cube->pending_event->base);

	drm_mode_config_cleanup(drm);
}

static const struct of_device_id cube_fpga_of_match[] = {
	{ .compatible = "cube,fpga-rpispi", },
	{ }
};
MODULE_DEVICE_TABLE(of, cube_fpga_of_match);

static const struct spi_device_id cube_fpga_id[] = {
	{ "fpga-rpispi", 0 },
	{ "cube,fpga-rpispi", 0 },
	{ }
};
MODULE_DEVICE_TABLE(spi, cube_fpga_id);

static struct spi_driver cube_fpga_driver = {
	.driver = {
		.name = DRIVER_NAME,
		.of_match_table = cube_fpga_of_match,
	},
	.probe = cube_fpga_probe,
	.remove = cube_fpga_remove,
	.id_table = cube_fpga_id,
};

module_spi_driver(cube_fpga_driver);

MODULE_AUTHOR("Bjoern");
MODULE_DESCRIPTION(DRIVER_DESC);
MODULE_LICENSE("GPL v2");
MODULE_VERSION("1.0.2");
