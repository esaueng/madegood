/**
 * Apple Weather's required attribution wordmark, linked to the data sources page. Both images
 * are in the page and the `dark:` variant shows one, so it follows the theme chosen on the
 * site (styles.css), not only the system setting a `<picture media>` would follow.
 */
export function AppleWeatherMark() {
  return (
    <a
      href="https://developer.apple.com/weatherkit/data-source-attribution/"
      className="inline-flex rounded-sm py-1"
    >
      <img
        src="/apple-weather-light.png"
        alt="Apple Weather attribution"
        width={77}
        height={14}
        className="dark:hidden"
      />
      <img
        src="/apple-weather-dark.png"
        alt="Apple Weather attribution"
        width={77}
        height={14}
        className="hidden dark:inline"
      />
    </a>
  );
}
