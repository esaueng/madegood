// Run in the browser console on the homepage, in Safari, Chrome and Firefox, at desktop and
// phone widths. Throws on the first problem; logs "OK" otherwise.
(async () => {
  const frame = () =>
    new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done)));

  // Choosing a sport shows its panel and doesn't move the section below. Document
  // coordinates, so scrolling to a radio doesn't count as a layout shift.
  const top = (element) => element.getBoundingClientRect().top + window.scrollY;
  const next = document.querySelector("#how");
  const baseline = top(next);
  const initial = document.querySelector(".names :checked");
  try {
    for (const sport of document.querySelectorAll(".names input")) {
      sport.click();
      const shown = [...document.querySelectorAll(".panel")].filter(
        (panel) => getComputedStyle(panel).visibility === "visible",
      );
      if (shown.length !== 1 || !shown[0].classList.contains(sport.id)) {
        throw new Error(`Incorrect visible panel for ${sport.id}`);
      }
      const shift = top(next) - baseline;
      if (Math.abs(shift) > 0.5) {
        throw new Error(`${sport.id} moved the next section by ${shift}px`);
      }
    }
  } finally {
    initial.click();
  }

  // The slider's minutes and the replay's seconds agree, within what one pixel is worth.
  const slider = document.querySelector(".slider input");
  const stage = document.querySelector(".stage");
  const start = slider.value;
  const last = 1078; // the session ends 2 s before the slider does
  const tolerance = 2 + 1080 / document.querySelector(".plot").clientWidth;
  try {
    // 9.95, 15.55, 15.8 and 16.6 are between two moments, such as "Downwind" and "Best 10 s".
    for (const minute of [0, 2.5, 4.9, 9, 9.95, 15.55, 15.7, 15.8, 16.6, 18]) {
      slider.value = minute;
      await frame();
      const style = getComputedStyle(stage);
      const seconds = Number(style.getPropertyValue("--s"));
      if (Math.abs(seconds - Math.min(last, minute * 60)) > tolerance) {
        throw new Error(`The slider is at ${minute} min, the replay at ${seconds} s`);
      }
      const moment = Number(style.getPropertyValue("--moment"));
      if (!Number.isInteger(moment)) {
        throw new Error(`At ${minute} min the label is between two moments: ${moment}`);
      }
    }
  } finally {
    slider.value = start;
  }
  console.log("OK");
})();
