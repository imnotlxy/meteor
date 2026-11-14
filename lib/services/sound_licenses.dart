// The sounds Meteor ships come from sound themes under Creative Commons
// licenses, which ask that their authors and licenses travel with the app.
import 'package:flutter/foundation.dart';

/// Adds the credits of the shipped sounds to the app's license registry, so
/// a license page lists them beside the packages'.
void registerSoundLicenses() {
  LicenseRegistry.addLicense(() => Stream.fromIterable(_soundLicenses));
}

/// The credits of a sound the app ships, which the license page lists apart
/// from the packages.
class SoundLicenseEntry extends LicenseEntryWithLineBreaks {
  const SoundLicenseEntry(super.packages, super.text);
}

const _soundLicenses = [
  SoundLicenseEntry(
    ['freedesktop.org sound theme: message'],
    'The sound of sent and received messages (assets/sounds/message.wav) is '
    '"message" from the freedesktop.org sound theme, '
    'https://gitlab.freedesktop.org/xdg/xdg-sound-theme, which takes it from '
    'the Borealis sound theme by Ivica Bukvic.\n\n'
    'Licensed under the Creative Commons Attribution-ShareAlike license, '
    'https://creativecommons.org/licenses/by-sa/3.0/legalcode. '
    'Converted from Ogg Vorbis to WAV, otherwise unchanged.',
  ),
  SoundLicenseEntry(
    ['KDE Ocean sound theme: phone-incoming-call'],
    'The ring of incoming calls (assets/sounds/phone_incoming_call.ogg and '
    '.m4a) is "phone-incoming-call" from the KDE Ocean sound theme, '
    'https://invent.kde.org/plasma/ocean-sound-theme.\n\n'
    'Copyright 2023 Guilherme Marçal Silva.\n\n'
    'Licensed under the Creative Commons Attribution-ShareAlike 4.0 '
    'International license, '
    'https://creativecommons.org/licenses/by-sa/4.0/legalcode. '
    'The Ogg file is unchanged; the M4A file is the same sound converted to '
    'AAC for Apple platforms.',
  ),
];
