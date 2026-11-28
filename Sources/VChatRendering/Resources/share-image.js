async function buildShareImage(title, rows) {
    const main = document.querySelector('main'), messages = document.querySelector('#messages');
    main.querySelector('h1').textContent = title;
    main.querySelector('footer').textContent = rows.length + ' 条消息 · VChat';
    const images = [];
    const css = ':host{display:block;--primary-text:#202e2a;--secondary-text:#526059;--primary-bg:white;--secondary-bg:#eff3ee;--border-color:#cdd6cf}*{box-sizing:border-box;max-width:100%}div.body{font:16px/1.6 -apple-system,sans-serif;overflow-wrap:anywhere;color:#202e2a}p{margin:.3em 0}pre,.detail{white-space:pre-wrap;font:13px/1.6 ui-monospace,monospace;background:#e9eee8;border-radius:8px;padding:10px}table{width:100%;border-collapse:collapse;font-size:14px}td,th{border:1px solid #cbd4cd;padding:4px 6px}img,svg{max-width:100%;height:auto}blockquote{margin:8px 0;padding-left:12px;border-left:3px solid #8ab09b}a{color:#206b53}ul,ol{padding-left:1.5em}h1,h2,h3{line-height:1.3}';
    const make = (tag, parent) => parent.appendChild(document.createElement(tag));
    for (const row of rows) {
        const article=make('article',messages); if(row.user) article.className='user';
        make('header',article).textContent=row.author;
        for (const part of row.parts.length ? row.parts : [{kind:'detail',text:'（无公开正文）'}]) {
            const host=make('section',article), root=host.attachShadow({mode:'open'});
            make('style',root).textContent=css;
            const body=make('div',root);body.className='body';
            if(part.kind==='image') make('img',body).src=part.text;
            else if(part.kind==='detail'||part.kind==='attachment'){
                const box=make('div',body);box.className='detail';box.textContent=part.text;
            } else {
                const temp=document.createElement('template');
                temp.innerHTML=part.kind==='markdown' ? marked.parse(part.text) : part.text;
                for(const node of temp.content.querySelectorAll('script,iframe,object,embed,link,meta,base,form,video,audio,source,template,noscript')) node.remove();
                for(const el of temp.content.querySelectorAll('*')) for(const attr of Array.from(el.attributes)) {
                    if(attr.name.toLowerCase().startsWith('on') || ['srcset','srcdoc','action','autofocus'].includes(attr.name)) el.removeAttribute(attr.name);
                }
                body.append(temp.content);
            }
            for(const img of body.querySelectorAll('img')){
                img.loading='eager'; images.push(img);
            }
        }
    }
    await Promise.race([Promise.all(images.map(i=>i.decode().catch(()=>{}))),new Promise(r=>setTimeout(r,6500))]);
    for(const img of images) if(!img.naturalWidth)img.replaceWith(document.createTextNode(img.alt || '〔图片未载入〕'));
    await document.fonts.ready;
    return Math.ceil(main.getBoundingClientRect().bottom);
}
