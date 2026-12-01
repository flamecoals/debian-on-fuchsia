# SDL 2 programs (e.g. Chocolate Doom) play through ALSA, which
# /etc/asound.conf sends to PulseAudio. Under Starnix, SDL's own PulseAudio
# backend lost its connection to PulseAudio after a few seconds to a minute in
# about one run in four, and stayed silent until restarted; through ALSA it
# didn't.
export SDL_AUDIODRIVER="${SDL_AUDIODRIVER:-alsa}"
