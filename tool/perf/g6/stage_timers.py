#!/usr/bin/env python3
"""Stage timers for the backfill: stage_timers.py main|next <checkout>. For a throwaway checkout of either side, not for the product."""
import sys,re
side,repo=sys.argv[1:3]
STAGE='''
pub fn g6_stage(name: &str, since: std::time::Instant) {
    use std::io::Write;
    static FILE: std::sync::OnceLock<Option<std::sync::Mutex<std::fs::File>>> = std::sync::OnceLock::new();
    let file = FILE.get_or_init(|| {
        let path = std::env::var_os("G6_STAGES")?;
        std::fs::OpenOptions::new().create(true).append(true).open(path).ok().map(std::sync::Mutex::new)
    });
    if let Some(file) = file {
        let micros = since.elapsed().as_micros();
        let at = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_micros());
        if let Ok(mut file) = file.lock() { let _ = writeln!(file, "{at} {name} {micros}"); }
    }
}
'''
def sub(path,pairs):
    s=open(path).read()
    for a,b in pairs:
        assert a in s,(path,a); s=s.replace(a,b)
    open(path,'w').write(s)
def t(name,expr): return '{ let g6 = std::time::Instant::now(); let g6_r = %s; %s("%s", g6); g6_r }'%(expr,F,name)
if side=='next':
    F='crate::search::g6_stage'; d=repo+'/native/meteor-matrix/src/'
    open(d+'search/mod.rs','a').write(STAGE)
    sub(d+'timelines/index_source.rs',[
     ('''let page = self
            .messages_answer(room_id, from, Direction::Backward, limit.into())
            .await?;''','let page = '+t('request','self.messages_answer(room_id, from, Direction::Backward, limit.into()).await')+'?;'),
     ('''self.store_history(room_id, &page.events)
            .await
            .map_err''',t('store_write','self.store_history(room_id, &page.events).await')+'.map_err'),
     ('events: self.events(room_id, ids).await?,','events: '+t('decrypt_read','self.events(room_id, ids).await')+'?,'),
    ])
    sub(d+'search/backfill.rs',[
     ('index.catch_up(room_id).await?;',t('catch_up','index.catch_up(room_id).await')+'?;'),
     ('index.take_history_page(room_id, from, page?).await?;',t('take_page','index.take_history_page(room_id, from, page?).await')+'?;'),
    ])
    sub(d+'search/indexer.rs',[
     ('let changes = self.changes_to(room_id, affected, &taken_away).await?;','let changes = '+t('doc_build','self.changes_to(room_id, affected, &taken_away).await')+'?;'),
     ('self.commit(changes).await?;',t('index_commit','self.commit(changes).await')+'?;'),
     ('let joins_the_store = from.is_some() && self.source.any_in_order(room_id, ids).await?;','let joins_the_store = from.is_some() && '+t('joins_check','self.source.any_in_order(room_id, ids).await')+'?;'),
     ('let new = self.without_indexed_messages(room_id, page.events).await?;','let new = '+t('filter_indexed','self.without_indexed_messages(room_id, page.events).await')+'?;'),
     ('''        self.save_progress(&state).await
    }

    /// Makes the room''','''        '''+t('save_progress','self.save_progress(&state).await')+'''
    }

    /// Makes the room'''),
    ])
else:
    F='crate::client::search_index::g6_stage'; d=repo+'/native/hub/src/client/search_index/'
    open(d+'mod.rs','a').write(STAGE)
    sub(d+'backfill.rs',[
     ('index.catch_up(room).await?;',t('catch_up','index.catch_up(room).await')+'?;'),
     ('page = room.messages(options) => page.map_err(IndexingError::Server)?,','page = async { '+t('request','room.messages(options).await')+' } => page.map_err(IndexingError::Server)?,'),
     ('index.take_history_page(room, from, page).await?;',t('take_page','index.take_history_page(room, from, page).await')+'?;'),
    ])
    sub(d+'mod.rs',[
     ('let change = message_change(room, cache, own_user_id, &message_id).await?;','let change = '+t('doc_build','message_change(room, cache, own_user_id, &message_id).await')+'?;'),
     ('            self.commit(changes).await?;\n','            '+t('index_commit','self.commit(changes).await')+'?;\n'),
     ('let joins_the_store = from.is_some() && has_stored_position(room, &events).await?;','let joins_the_store = from.is_some() && '+t('joins_check','has_stored_position(room, &events).await')+'?;'),
     ('let new = self.without_indexed_messages(room, &events).await?;','let new = '+t('filter_indexed','self.without_indexed_messages(room, &events).await')+'?;'),
     ('''        self.save_progress(&state).await
    }

    /// Makes `room`''','''        '''+t('save_progress','self.save_progress(&state).await')+'''
    }

    /// Makes `room`'''),
    ])
