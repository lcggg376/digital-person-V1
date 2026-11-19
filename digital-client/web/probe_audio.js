// Only the separate probe entry point calls this; no microphone is opened.
if (new URLSearchParams(location.search).get('probes') === '1') {
  let context, source, original;
  window.demoProbe = {
    report(value) {
      let output = document.getElementById('demo-probe-result');
      if (!output) {
        output = document.createElement('script');
        output.type = 'application/json';
        output.id = 'demo-probe-result';
        document.body.append(output);
      }
      output.textContent = value;
    },
    async install() {
      context = new AudioContext({sampleRate: 48000});
      await context.resume();
      const destination = context.createMediaStreamDestination();
      const buffer = context.createBuffer(1, 48000 * 4, 48000);
      const samples = buffer.getChannelData(0);
      for (let i = 0; i < samples.length; i++) {
        samples[i] = 0.25 * Math.sin(2 * Math.PI * 800 * i / 48000);
      }
      source = context.createBufferSource();
      source.buffer = buffer;
      source.connect(destination);
      original = navigator.mediaDevices.getUserMedia;
      navigator.mediaDevices.getUserMedia = async () => destination.stream.clone();
      return context.sampleRate;
    },
    start() { source.start(); },
    async cleanup() {
      if (original) navigator.mediaDevices.getUserMedia = original;
      original = null;
      await context?.close();
    }
  };
}
