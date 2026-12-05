// Plain types shared by lib/api, lib/format and the ui/ components. Kept free of browser APIs
// so tests that render components type-check without the DOM library.

export type Units = "metric" | "imperial" | "nautical";
export type Sport = "sailing" | "windsurfing" | "motorboating" | "kayak" | "canoe" | "sup";
