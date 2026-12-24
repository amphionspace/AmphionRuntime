/** Presentation only: preserve token pieces, English word spaces and mixed-script gaps. */
export function renderV95Text(text: string): string {
  return text.trim().replace(/([\u3007\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]) +(?=[\u3007\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff])/g, '$1');
}
