import rawCatalog from "./locales/en.json?raw";
import { catalogs } from "./translate";

const copy = JSON.parse(rawCatalog).onboarding.import;
const onboarding = catalogs.en.onboarding as { import: Record<string, unknown> };

// The import picker and its progress messages only appear after the first frame.
catalogs.en = {
	...catalogs.en,
	onboarding: { ...onboarding, import: { ...onboarding.import, ...copy } },
};
