//! Why a file cannot be played, told apart by GStreamer's typed signals: the
//! missing-plugin element messages of `pbutils` and the domain of an error,
//! never its text.

use gstreamer as gst;
use gstreamer_pbutils as gst_pbutils;
use serde::Serialize;

/// A decoder, demuxer or other element playback needed but could not find.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MissingPlugin {
    /// Human-readable and localized by GStreamer, e.g. "H.264 (Main Profile)
    /// decoder".
    pub description: String,
    /// The codec installer string, e.g.
    /// `gstreamer|1.0|meteor|H.264 decoder|decoder-video/x-h264, …`.
    pub installer_detail: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum Failure {
    /// Installing GStreamer plugins would make the file playable.
    MissingPlugins {
        plugins: Vec<MissingPlugin>,
    },
    /// GStreamer itself could not be initialized.
    Unavailable,
    /// The file is gone or unreadable.
    NotFound,
    /// Not a media file GStreamer understands, or a broken one.
    Unsupported,
    /// Whoever asked stopped waiting for the answer.
    Cancelled,
    Other,
}

impl Failure {
    /// What an error posted on a player's bus means. A missing decoder shows
    /// up as `CodecNotFound` once the missing-plugin messages that name it
    /// were posted, so those are passed in.
    pub fn from_error(error: &gst::glib::Error, missing: &[MissingPlugin]) -> Self {
        if !missing.is_empty() {
            return Self::MissingPlugins {
                plugins: missing.to_vec(),
            };
        }
        if let Some(stream) = error.kind::<gst::StreamError>() {
            return match stream {
                gst::StreamError::CodecNotFound => Self::MissingPlugins {
                    plugins: Vec::new(),
                },
                _ => Self::Unsupported,
            };
        }
        if let Some(core) = error.kind::<gst::CoreError>() {
            return match core {
                gst::CoreError::MissingPlugin => Self::MissingPlugins {
                    plugins: Vec::new(),
                },
                _ => Self::Other,
            };
        }
        if let Some(resource) = error.kind::<gst::ResourceError>() {
            return match resource {
                gst::ResourceError::NotFound
                | gst::ResourceError::OpenRead
                | gst::ResourceError::Read
                | gst::ResourceError::NotAuthorized => Self::NotFound,
                _ => Self::Other,
            };
        }
        Self::Other
    }
}

/// The missing plugin an element message reports, if it is one.
pub fn missing_plugin(message: &gst::MessageRef) -> Option<MissingPlugin> {
    let missing = gst_pbutils::MissingPluginMessage::parse(message).ok()?;
    Some(MissingPlugin {
        description: missing.description().to_string(),
        installer_detail: missing.installer_detail().to_string(),
    })
}

/// Records each missing plugin once: `decodebin` may ask again for every
/// stream of the same type.
pub fn remember(missing: &mut Vec<MissingPlugin>, plugin: MissingPlugin) {
    if !missing
        .iter()
        .any(|known| known.installer_detail == plugin.installer_detail)
    {
        missing.push(plugin);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn init() {
        if let Err(error) = gst::init() {
            panic!("GStreamer did not initialize: {error}");
        }
    }

    fn h264_decoder_message() -> gst::Message {
        let caps = gst::Caps::builder("video/x-h264")
            .field("stream-format", "avc")
            .build();
        // Like decodebin's, the message needs the element that posts it.
        let decodebin = gst::Bin::new();
        gst_pbutils::MissingPluginMessage::builder_for_decoder(&caps)
            .src(&decodebin)
            .build()
    }

    #[test]
    fn a_missing_decoder_message_names_the_decoder() {
        init();
        let message = h264_decoder_message();
        let Some(plugin) = missing_plugin(&message) else {
            panic!("the message was not recognized as a missing plugin");
        };
        assert!(plugin.installer_detail.contains("decoder-video/x-h264"));
        assert!(!plugin.description.is_empty());
    }

    #[test]
    fn other_element_messages_are_not_missing_plugins() {
        init();
        let message = gst::message::Element::new(gst::Structure::new_empty("level"));
        assert_eq!(missing_plugin(&message), None);
    }

    #[test]
    fn the_same_plugin_is_remembered_once() {
        init();
        let message = h264_decoder_message();
        let mut missing = Vec::new();
        for _ in 0..3 {
            if let Some(plugin) = missing_plugin(&message) {
                remember(&mut missing, plugin);
            }
        }
        assert_eq!(missing.len(), 1);
    }

    #[test]
    fn errors_are_classified_by_domain() {
        init();
        let codec = gst::glib::Error::new(gst::StreamError::CodecNotFound, "any text");
        assert_eq!(
            Failure::from_error(&codec, &[]),
            Failure::MissingPlugins {
                plugins: Vec::new()
            }
        );
        let missing_element = gst::glib::Error::new(gst::CoreError::MissingPlugin, "any text");
        assert!(matches!(
            Failure::from_error(&missing_element, &[]),
            Failure::MissingPlugins { .. }
        ));
        let gone = gst::glib::Error::new(gst::ResourceError::NotFound, "missing plug-in");
        assert_eq!(Failure::from_error(&gone, &[]), Failure::NotFound);
        let broken = gst::glib::Error::new(gst::StreamError::Demux, "missing plug-in");
        assert_eq!(Failure::from_error(&broken, &[]), Failure::Unsupported);
    }

    #[test]
    fn reported_missing_plugins_win_over_the_error_domain() {
        init();
        let plugin = MissingPlugin {
            description: "H.264 decoder".into(),
            installer_detail: "decoder-video/x-h264".into(),
        };
        let error = gst::glib::Error::new(gst::StreamError::Failed, "any text");
        assert_eq!(
            Failure::from_error(&error, std::slice::from_ref(&plugin)),
            Failure::MissingPlugins {
                plugins: vec![plugin]
            }
        );
    }
}
