// Executed in the audio rendering thread. No input is played back.
class VoiceTestCapture extends AudioWorkletProcessor {
  constructor({ processorOptions }) {
    super();
    this.buffer = new ArrayBuffer(processorOptions.frames * 2);
    this.view = new DataView(this.buffer);
    this.frames = 0;
    this.port.onmessage = () => this.finish();
  }
  finish() {
    if (!this.buffer) return;
    const pcm = this.buffer.slice(0, this.frames * 2);
    this.buffer = null;
    this.port.postMessage(pcm, [pcm]);
  }
  process([input]) {
    if (!this.buffer) return false;
    for (const sample of input[0] ?? []) {
      const value = Math.max(-1, Math.min(1, sample));
      this.view.setInt16(this.frames++ * 2, value * (value < 0 ? 0x8000 : 0x7fff), true);
      if (this.frames * 2 === this.buffer.byteLength) {
        this.finish();
        return false;
      }
    }
    return true;
  }
}
registerProcessor('voice-test-capture', VoiceTestCapture);
