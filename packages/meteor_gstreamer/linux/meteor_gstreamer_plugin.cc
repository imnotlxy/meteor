// Hands the Rust player's frames to Flutter: a pixel buffer texture per
// video player, created and released on Rust's request. Everything else
// about playback lives in Rust, which Dart calls directly over FFI.

#include "include/meteor_gstreamer/meteor_gstreamer_plugin.h"

#include <cstdint>

extern "C" {
struct MeteorGstTextureApi {
  void* (*create)(const void* slot, int64_t* id);
  void (*frame_available)(void* texture);
  void (*destroy)(void* texture);
};

void meteor_gst_install_texture_api(MeteorGstTextureApi api);
void* meteor_gst_frame_slot_take(const void* slot);
void meteor_gst_frame_pixels(const void* frame,
                             const uint8_t** buffer,
                             uint32_t* width,
                             uint32_t* height);
void meteor_gst_frame_release(const void* slot, void* frame);
void meteor_gst_frame_slot_release(const void* slot);
}

G_DECLARE_FINAL_TYPE(MeteorGstTexture,
                     meteor_gst_texture,
                     METEOR_GST,
                     TEXTURE,
                     FlPixelBufferTexture)

// Flutter's raster thread looks textures up without taking a reference, so
// it may still copy from one the platform thread just unregistered. A
// texture is therefore never freed: once its player is gone it waits in a
// pool for the next one, and only ever stops showing what it owns itself.
struct _MeteorGstTexture {
  FlPixelBufferTexture parent_instance;
  // Guards `slot`, `shown` and `stale` between the raster thread and the
  // platform thread.
  GMutex lock;
  // The player's frames, with a reference of the texture's own; null once
  // the player is gone.
  const void* slot;
  // The frame Flutter last copied from, owned by the texture. Flutter reads
  // it after copy_pixels returns, and the raster thread is the only one to
  // call copy_pixels, so it is only replaced there, by the next copy.
  void* shown;
  // Set when a new player takes the texture over, so its previous player's
  // last frame is not shown again.
  gboolean stale;
  // Touched on the platform thread only.
  gboolean registered;
  // Set while a frame notice is on its way to the platform thread.
  gint notice_pending;
};

G_DEFINE_TYPE(MeteorGstTexture,
              meteor_gst_texture,
              fl_pixel_buffer_texture_get_type())

static gboolean meteor_gst_texture_copy_pixels(FlPixelBufferTexture* texture,
                                               const uint8_t** buffer,
                                               uint32_t* width,
                                               uint32_t* height,
                                               GError** error) {
  MeteorGstTexture* self = METEOR_GST_TEXTURE(texture);
  g_mutex_lock(&self->lock);
  if (self->stale) {
    meteor_gst_frame_release(nullptr, self->shown);
    self->shown = nullptr;
    self->stale = FALSE;
  }
  void* newest =
      self->slot != nullptr ? meteor_gst_frame_slot_take(self->slot) : nullptr;
  if (newest != nullptr) {
    meteor_gst_frame_release(self->slot, self->shown);
    self->shown = newest;
  }
  if (self->shown != nullptr) {
    meteor_gst_frame_pixels(self->shown, buffer, width, height);
  }
  gboolean copied = self->shown != nullptr;
  g_mutex_unlock(&self->lock);
  if (!copied) {
    g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_PENDING,
                        "No video frame yet");
  }
  return copied;
}

static void meteor_gst_texture_class_init(MeteorGstTextureClass* klass) {
  FL_PIXEL_BUFFER_TEXTURE_CLASS(klass)->copy_pixels =
      meteor_gst_texture_copy_pixels;
}

static void meteor_gst_texture_init(MeteorGstTexture* self) {
  g_mutex_init(&self->lock);
}

// Hands the texture's reference to the player's frames back to Rust. The
// frame it shows stays, as the raster thread may be reading it right now.
static void detach_slot(MeteorGstTexture* self) {
  g_mutex_lock(&self->lock);
  const void* slot = self->slot;
  self->slot = nullptr;
  g_mutex_unlock(&self->lock);
  meteor_gst_frame_slot_release(slot);
}

// Owned for the life of the process: Flutter keeps the engine across hot
// restarts, and Rust players may outlive any one Dart isolate.
static FlTextureRegistrar* texture_registrar = nullptr;

// Rust calls in from Dart's thread, the appsink's streaming threads and each
// player's control thread, while Flutter expects the registrar to be used
// on the platform thread, which owns the default main context. Everything
// below hops there first.

// Textures whose players are gone, touched on the platform thread only. It
// holds no more than the most players that ever played at once.
static GPtrArray* idle_textures = nullptr;
static guint textures_made = 0;

static MeteorGstTexture* take_texture(const void* slot) {
  MeteorGstTexture* texture;
  if (idle_textures != nullptr && idle_textures->len > 0) {
    texture = METEOR_GST_TEXTURE(
        g_ptr_array_steal_index_fast(idle_textures, idle_textures->len - 1));
  } else {
    texture = METEOR_GST_TEXTURE(
        g_object_new(meteor_gst_texture_get_type(), nullptr));
    textures_made++;
    g_log("meteor_gstreamer", G_LOG_LEVEL_DEBUG, "Video textures: %u",
          textures_made);
  }
  g_mutex_lock(&texture->lock);
  texture->slot = slot;
  texture->stale = texture->shown != nullptr;
  g_mutex_unlock(&texture->lock);
  return texture;
}

static void put_texture_away(MeteorGstTexture* texture) {
  if (idle_textures == nullptr) {
    idle_textures = g_ptr_array_new();
  }
  g_ptr_array_add(idle_textures, texture);
}

struct RegisterRequest {
  const void* slot;
  MeteorGstTexture* texture;
  gboolean done;
  GMutex mutex;
  GCond cond;
};

static gboolean register_on_platform_thread(gpointer data) {
  RegisterRequest* request = static_cast<RegisterRequest*>(data);
  MeteorGstTexture* texture = take_texture(request->slot);
  texture->registered =
      texture_registrar != nullptr &&
      fl_texture_registrar_register_texture(texture_registrar,
                                            FL_TEXTURE(texture));
  if (!texture->registered) {
    // Rust keeps its reference when creation fails.
    g_mutex_lock(&texture->lock);
    texture->slot = nullptr;
    g_mutex_unlock(&texture->lock);
    put_texture_away(texture);
    texture = nullptr;
  }
  g_mutex_lock(&request->mutex);
  request->texture = texture;
  request->done = TRUE;
  g_cond_signal(&request->cond);
  g_mutex_unlock(&request->mutex);
  return G_SOURCE_REMOVE;
}

// Dart runs on the platform thread unless the app asks for a thread of its
// own, so this normally registers right away rather than waiting.
static void* create_texture(const void* slot, int64_t* id) {
  RegisterRequest request = {};
  request.slot = slot;
  g_mutex_init(&request.mutex);
  g_cond_init(&request.cond);
  g_main_context_invoke(nullptr, register_on_platform_thread, &request);
  g_mutex_lock(&request.mutex);
  while (!request.done) {
    g_cond_wait(&request.cond, &request.mutex);
  }
  g_mutex_unlock(&request.mutex);
  g_mutex_clear(&request.mutex);
  g_cond_clear(&request.cond);
  if (request.texture == nullptr) {
    return nullptr;
  }
  *id = fl_texture_get_id(FL_TEXTURE(request.texture));
  return request.texture;
}

static gboolean mark_frame_on_platform_thread(gpointer data) {
  MeteorGstTexture* self = METEOR_GST_TEXTURE(data);
  g_atomic_int_set(&self->notice_pending, 0);
  if (self->registered) {
    fl_texture_registrar_mark_texture_frame_available(texture_registrar,
                                                      FL_TEXTURE(self));
  }
  return G_SOURCE_REMOVE;
}

static void texture_frame_available(void* texture) {
  MeteorGstTexture* self = METEOR_GST_TEXTURE(texture);
  // Flutter shows the newest frame when it gets to it, so one notice covers
  // every frame that arrives before it is delivered.
  if (!g_atomic_int_compare_and_exchange(&self->notice_pending, 0, 1)) {
    return;
  }
  g_main_context_invoke_full(nullptr, G_PRIORITY_DEFAULT,
                             mark_frame_on_platform_thread,
                             g_object_ref(self), g_object_unref);
}

static gboolean unregister_on_platform_thread(gpointer data) {
  MeteorGstTexture* self = METEOR_GST_TEXTURE(data);
  if (self->registered) {
    self->registered = FALSE;
    fl_texture_registrar_unregister_texture(texture_registrar,
                                            FL_TEXTURE(self));
  }
  detach_slot(self);
  put_texture_away(self);
  return G_SOURCE_REMOVE;
}

static void destroy_texture(void* texture) {
  g_main_context_invoke(nullptr, unregister_on_platform_thread, texture);
}

void meteor_gstreamer_plugin_register_with_registrar(
    FlPluginRegistrar* registrar) {
  if (texture_registrar == nullptr) {
    texture_registrar = FL_TEXTURE_REGISTRAR(
        g_object_ref(fl_plugin_registrar_get_texture_registrar(registrar)));
  }
  meteor_gst_install_texture_api(
      {create_texture, texture_frame_available, destroy_texture});
}
