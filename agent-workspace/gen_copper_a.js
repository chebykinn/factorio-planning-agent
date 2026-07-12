const g=[];
// --- unload station (train arrives northbound on rail x=-21, stop at north end)
g.push({name:"train-stop",x:-19,y:94,direction:"north"});
for(let y=101.5;y<=114.5;y++) g.push({name:"fast-inserter",x:-19.5,y,direction:"west"}); //pick wagon -> drop belt
// --- ore belt (south) x=-18.5
for(let y=101.5;y<=127.5;y++) g.push({name:"transport-belt",x:-18.5,y,direction:"south"});
// --- 12 steel furnaces + inserters
for(let y=104;y<=126;y+=2){
  g.push({name:"steel-furnace",x:-16,y});
  g.push({name:"inserter",x:-17.5,y:y-0.5,direction:"west"});   // belt -> furnace
  g.push({name:"inserter",x:-14.5,y:y-0.5,direction:"west"});   // furnace -> plate belt
}
// --- power
g.push({name:"big-electric-pole",x:-11,y:108});
for(const y of [100.5,106.5,112.5,118.5,124.5]) g.push({name:"medium-electric-pole",x:-17.5,y});
console.log(JSON.stringify({meta:"copper-rail-outpost-west PHASE A: base unload station + 12 steel furnaces",ghosts:g},null,0));
