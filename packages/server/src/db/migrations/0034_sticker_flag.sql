-- 「表情」类型筛选（MessageFlag.sticker = 128）补上超级表情和只有小黄脸的消息（domain/segments.ts 的 messageFlags，2026-12-22）。
-- 以前只有表情图片、商城表情带这一位；已存档的按同样的规则补。只改 flags，客户端不靠这一位显示，不推进 pts。
UPDATE "messages" m SET "flags" = m.flags | 128
 WHERE (m.flags & 128) = 0
   AND m.segments @> '[{"type":"face"}]'
   AND (
     m.segments @> '[{"type":"face","isLarge":true}]'
     OR NOT EXISTS (
       SELECT 1 FROM jsonb_array_elements(m.segments) s
        WHERE s->>'type' NOT IN ('face', 'reply')
          AND NOT (s->>'type' = 'text' AND btrim(COALESCE(s->>'text', '')) = '')
     )
   );
