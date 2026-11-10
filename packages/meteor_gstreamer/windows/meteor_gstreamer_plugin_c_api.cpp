// Hands the Rust player's frames to Flutter: a pixel buffer texture per
// video player, created and released on Rust's request. Everything else
// about playback lives in Rust, which Dart calls directly over FFI.

#include "include/meteor_gstreamer/meteor_gstreamer_plugin_c_api.h"

#include <flutter_texture_registrar.h>
#include <windows.h>

#include <cstdint>
#include <mutex>

namespace {

struct TextureApi {
  void* (*create)(const void* slot, int64_t* id);
  void (*frame_available)(void* texture);
  void (*destroy)(void* texture);
};

// The Rust library is built and bundled by the package's build hook, apart
// from this plugin, so its functions are looked up when the plugin loads.
struct RustLibrary {
  void (*install_texture_api)(TextureApi api);
  void* (*frame_slot_take)(const void* slot);
  void (*frame_pixels)(const void* frame,
                       const uint8_t** buffer,
                       uint32_t* width,
                       uint32_t* height);
  void (*frame_release)(const void* slot, void* frame);
  void (*frame_slot_release)(const void* slot);
};

RustLibrary rust = {};

template <typename Function>
bool Lookup(HMODULE library, const char* name, Function* function) {
  *function = reinterpret_cast<Function>(GetProcAddress(library, name));
  return *function != nullptr;
}

bool LoadRustLibrary() {
  HMODULE library = LoadLibraryW(L"meteor_gstreamer.dll");
  return library != nullptr &&
         Lookup(library, "meteor_gst_install_texture_api",
                &rust.install_texture_api) &&
         Lookup(library, "meteor_gst_frame_slot_take", &rust.frame_slot_take) &&
         Lookup(library, "meteor_gst_frame_pixels", &rust.frame_pixels) &&
         Lookup(library, "meteor_gst_frame_release", &rust.frame_release) &&
         Lookup(library, "meteor_gst_frame_slot_release",
                &rust.frame_slot_release);
}

struct Texture {
  int64_t id = -1;
  // Guards `slot` and `shown` between Flutter's raster thread and whichever
  // thread lets go of the texture.
  std::mutex lock;
  // The player's frames, with a reference of the texture's own.
  const void* slot = nullptr;
  // The frame Flutter last copied from, owned by the texture. Flutter reads
  // it after the copy callback returns, and the raster thread is the only
  // one to call it, so it is only replaced there, by the next copy.
  void* shown = nullptr;
  FlutterDesktopPixelBuffer buffer = {};
};

// Rust calls in from Dart's thread, the appsink's streaming threads and each
// player's control thread, and Rust players may outlive the engine, whose
// registrar must not be used once it is gone. Flutter's texture registrar
// itself may be used from any thread.
std::mutex registrar_lock;
FlutterDesktopTextureRegistrarRef texture_registrar = nullptr;

const FlutterDesktopPixelBuffer* CopyPixels(size_t, size_t, void* user_data) {
  Texture* texture = static_cast<Texture*>(user_data);
  std::lock_guard<std::mutex> guard(texture->lock);
  void* newest = texture->slot != nullptr
                     ? rust.frame_slot_take(texture->slot)
                     : nullptr;
  if (newest != nullptr) {
    rust.frame_release(texture->slot, texture->shown);
    texture->shown = newest;
  }
  if (texture->shown == nullptr) {
    return nullptr;
  }
  uint32_t frame_width = 0;
  uint32_t frame_height = 0;
  rust.frame_pixels(texture->shown, &texture->buffer.buffer, &frame_width,
                    &frame_height);
  texture->buffer.width = frame_width;
  texture->buffer.height = frame_height;
  return &texture->buffer;
}

// Hands the texture's reference to the player's frames back to Rust.
void DetachSlot(Texture* texture) {
  const void* slot;
  {
    std::lock_guard<std::mutex> guard(texture->lock);
    slot = texture->slot;
    texture->slot = nullptr;
  }
  rust.frame_slot_release(slot);
}

void* CreateTexture(const void* slot, int64_t* id) {
  std::lock_guard<std::mutex> guard(registrar_lock);
  if (texture_registrar == nullptr) {
    return nullptr;
  }
  Texture* texture = new Texture();
  texture->slot = slot;
  FlutterDesktopTextureInfo info = {};
  info.type = kFlutterDesktopPixelBufferTexture;
  info.pixel_buffer_config.callback = CopyPixels;
  info.pixel_buffer_config.user_data = texture;
  texture->id = FlutterDesktopTextureRegistrarRegisterExternalTexture(
      texture_registrar, &info);
  if (texture->id < 0) {
    // Rust keeps its reference when creation fails.
    delete texture;
    return nullptr;
  }
  *id = texture->id;
  return texture;
}

void TextureFrameAvailable(void* texture) {
  std::lock_guard<std::mutex> guard(registrar_lock);
  if (texture_registrar != nullptr) {
    FlutterDesktopTextureRegistrarMarkExternalTextureFrameAvailable(
        texture_registrar, static_cast<Texture*>(texture)->id);
  }
}

// Flutter calls this once its raster thread no longer copies from the
// texture.
void TextureUnregistered(void* user_data) {
  Texture* texture = static_cast<Texture*>(user_data);
  DetachSlot(texture);
  rust.frame_release(nullptr, texture->shown);
  delete texture;
}

void DestroyTexture(void* handle) {
  Texture* texture = static_cast<Texture*>(handle);
  std::lock_guard<std::mutex> guard(registrar_lock);
  if (texture_registrar != nullptr) {
    FlutterDesktopTextureRegistrarUnregisterExternalTexture(
        texture_registrar, texture->id, TextureUnregistered, texture);
  } else {
    // The engine went away with the texture still registered, and nothing
    // tells when its raster thread is done with it, so the texture and the
    // frame it shows are left alone.
    DetachSlot(texture);
  }
}

void RegistrarDestroyed(FlutterDesktopPluginRegistrarRef) {
  std::lock_guard<std::mutex> guard(registrar_lock);
  texture_registrar = nullptr;
}

}  // namespace

void MeteorGstreamerPluginCApiRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar) {
  // Without the library Dart finds none either, and reports every video as
  // not playable.
  if (rust.install_texture_api == nullptr && !LoadRustLibrary()) {
    rust = {};
    return;
  }
  {
    std::lock_guard<std::mutex> guard(registrar_lock);
    texture_registrar = FlutterDesktopRegistrarGetTextureRegistrar(registrar);
  }
  FlutterDesktopPluginRegistrarSetDestructionHandler(registrar,
                                                     RegistrarDestroyed);
  rust.install_texture_api(
      {CreateTexture, TextureFrameAvailable, DestroyTexture});
}
