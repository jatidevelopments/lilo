import rawCatalog from "./locales/en.json?raw";
import { catalogs } from "./translate";

// Onboarding and its tips only appear with the deferred chrome, after the first frame.
catalogs.en = { ...catalogs.en, onboarding: JSON.parse(rawCatalog).onboarding };
