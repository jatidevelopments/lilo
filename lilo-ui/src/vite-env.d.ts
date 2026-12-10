/// <reference types="svelte" />
/// <reference types="vite/client" />

declare module "*?import-copy" {
	const copy: Record<string, unknown>;
	export default copy;
}
