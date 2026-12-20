// Coalesce bursts without delaying indefinitely under a continuous event stream.
// The generation is captured by each Native subscription, never read by an old callback.
export class ProductStatusEvents {
  private generation: number = 0;
  private active: boolean = false;
  private timer: number = -1;
  private publish: () => void;

  constructor(publish: () => void) { this.publish = publish; }

  start(): number {
    this.stop();
    this.active = true;
    return this.generation;
  }

  notify(generation: number): void {
    if (!this.active || generation !== this.generation || this.timer >= 0) {
      return;
    }
    this.timer = setTimeout((): void => {
      if (this.active && generation === this.generation) {
        this.timer = -1;
        this.publish();
      }
    }, 50);
  }

  stop(): void {
    this.active = false;
    this.generation++;
    if (this.timer >= 0) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
  }
}
