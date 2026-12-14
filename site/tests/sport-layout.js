// Run in the browser console on the homepage at desktop and phone widths.
// Check document coordinates so scrolling to a radio doesn't count as a layout shift.
(() => {
  const initial = document.querySelector(".choice:checked");
  const top = (element) => element.getBoundingClientRect().top + window.scrollY;
  const tour = document.querySelector("#how");
  const baseline = top(tour);
  try {
    for (const choice of document.querySelectorAll(".choice")) {
      choice.click();
      const panels = [...document.querySelectorAll(".panel")].filter(
        (panel) =>
          panel.getClientRects().length && getComputedStyle(panel).visibility === "visible",
      );
      if (panels.length !== 1 || !panels[0].classList.contains(choice.id)) {
        throw new Error(`Incorrect visible panel for ${choice.id}`);
      }
      const shift = top(tour) - baseline;
      if (Math.abs(shift) > 0.5) {
        throw new Error(`${choice.id} moved the next section by ${shift}px`);
      }
    }
  } finally {
    initial.click();
  }
})();
