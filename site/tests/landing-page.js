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

  // The boat never covers a word at any of the slider's steps (this takes about 12 s). Dots on
  // the outlines of its hull and sail show where they are: Safari's getScreenCTM leaves out the
  // turn of the drawing.
  const words = (element) => {
    const range = document.createRange();
    range.selectNodeContents(element);
    return [...range.getClientRects()];
  };
  const hull = document.querySelector(".hull");
  const dots = [...hull.querySelectorAll(".deck, .sail")].flatMap((path) =>
    Array.from({ length: 24 }, (_, index) => {
      const point = path.getPointAtLength((path.getTotalLength() * index) / 24);
      const dot = document.createElementNS("http://www.w3.org/2000/svg", "circle");
      dot.setAttribute("cx", point.x);
      dot.setAttribute("cy", point.y);
      dot.setAttribute("r", 0.01);
      return hull.appendChild(dot);
    }),
  );
  const moment = document.querySelector(".moment");
  moment.style.width = "max-content"; // its text is generated, so a range can't measure it
  try {
    for (let step = 0; step <= 360; step++) {
      slider.value = step / 20;
      await frame();
      const boat = dots.map((dot) => dot.getBoundingClientRect());
      const text = [
        ...[...document.querySelectorAll(".masthead a, .pitch > *, .live dt, .example")].map(
          (element) => [element.textContent.trim(), words(element)],
        ),
        ...[moment, ...document.querySelectorAll(".live dd")].map((element) => [
          element.className,
          [element.getBoundingClientRect()],
        ]),
      ];
      for (const [name, boxes] of text) {
        for (const box of boxes) {
          const edge = box.height * 0.15; // the empty strip above and below the letters
          const hit = boat.some(
            ({ x, y }) =>
              x > box.left && x < box.right && y > box.top + edge && y < box.bottom - edge,
          );
          if (hit) {
            throw new Error(`The boat covers "${name}" at ${slider.value} min`);
          }
        }
      }
    }
  } finally {
    slider.value = start;
    moment.style.width = "";
    for (const dot of dots) {
      dot.remove();
    }
  }
  console.log("OK");
})();
