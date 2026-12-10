import copy from "./locales/en.json?import-copy";
import { catalogs } from "./translate";

const onboarding = catalogs.en.onboarding as { import: Record<string, unknown> };

// The import picker and its progress messages only appear after the first frame.
catalogs.en = {
	...catalogs.en,
	onboarding: { ...onboarding, import: { ...onboarding.import, ...copy } },
};
