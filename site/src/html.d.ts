// The pages in pages/, which the build brings in as text.
declare module "*.html" {
  const text: string;
  export default text;
}

// The pictures in media/, named *.bin so the build brings them in as bytes (Wrangler's default rule for .bin).
declare module "*.bin" {
  const bytes: ArrayBuffer;
  export default bytes;
}
