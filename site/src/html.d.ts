// The pages in pages/, which the build brings in as text.
declare module "*.html" {
  const text: string;
  export default text;
}
